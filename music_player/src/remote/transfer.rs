//! 只向用户选定的工作目录新建音乐相关文件。服务端发布后分块回读，校验完成才报告成功。
use super::{
    CANCELLED, CHUNK_SIZE, Chunk, Client, Entry, INVALID, MAX_TOTAL, extension, join, track_dir,
    valid_name,
};
use crate::{lyrics, media, media::Track};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    io::{Read, Seek, SeekFrom},
    ops::ControlFlow::{Break, Continue},
};

const READ_ERROR: &str = "无法读取本地文件，请检查文件是否已更改";
const MISMATCH: &str = "远程文件与本地内容不一致，未覆盖同名文件";

fn file_limit(path: &str) -> Result<u64, String> {
    if !path.split('/').all(valid_name) {
        return Err("请选择工作目录内的文件".into());
    }
    let name = path.rsplit('/').next().unwrap_or_default();
    if extension(name).is_some() {
        Ok(MAX_TOTAL)
    } else if lyrics::lrc_stem(name).is_some() {
        Ok(lyrics::MAX_BYTES as u64)
    } else if media::is_cover_name(name) {
        Ok(media::MAX_COVER_BYTES)
    } else if name.ends_with(".comments.json") {
        Ok(CHUNK_SIZE)
    } else {
        Err("仅支持上传音乐、歌词、封面和歌曲评论".into())
    }
}

impl Client {
    pub fn create_folder(
        &self,
        dir: &str,
        name: &str,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<String, String> {
        if !valid_name(name)
            || name.trim() != name
            || name.chars().any(char::is_control)
            || (!dir.is_empty() && !dir.split('/').all(valid_name))
        {
            return Err("请输入有效的文件夹名称".into());
        }
        if cancelled() {
            return Err(CANCELLED.into());
        }
        let path = join(dir, name);
        if !self.call::<bool>(json!({"op":"mkdir", "path":path}), cancelled)? {
            return Err(INVALID.into());
        }
        Ok(path)
    }

    fn entry_at(&self, path: &str, cancelled: &dyn Fn() -> bool) -> Result<Option<Entry>, String> {
        let (dir, name) = path.rsplit_once('/').unwrap_or(("", path));
        let mut found = None;
        self.visit_dir(dir, cancelled, |entry| {
            // page 按文件名升序分页，命中或越过目标后无需继续请求下一页。
            if entry.name.as_str() < name {
                return Continue(());
            }
            if entry.name == name {
                found = Some(entry);
            }
            Break(())
        })?;
        Ok(found)
    }

    pub fn song_comments(
        &self,
        track: &Track,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Option<Vec<u8>>, String> {
        track_dir(track)?;
        let path = track.path.with_extension("comments.json");
        let path = path.to_str().ok_or("远程曲目路径无效")?;
        let Some(entry) = self.entry_at(path, cancelled)? else {
            return Ok(None);
        };
        if !entry.is_file_within(CHUNK_SIZE) {
            return Err("远程评论文件无效或超过 4 MiB".into());
        }
        let bytes = self.sidecar_bytes(path, CHUNK_SIZE, cancelled)?;
        if bytes.is_empty() {
            return Err("远程评论文件已更改，请重试".into());
        }
        Ok(Some(bytes))
    }

    /// 返回回读核验后的 SHA-256。重复上传必须逐块核验同名文件，不按名称或大小跳过。
    pub fn upload_verified(
        &self,
        path: &str,
        input: &mut (impl Read + Seek),
        progress: &dyn Fn(&str, u64, u64) -> bool,
    ) -> Result<String, String> {
        let limit = file_limit(path)?;
        let total = input.seek(SeekFrom::End(0)).map_err(|_| READ_ERROR)?;
        if total == 0 || total > limit {
            return Err("文件为空或超过该类型的大小限制".into());
        }
        let existing = self.entry_at(path, &|| !progress("读取", 0, total))?;
        if let Some(entry) = &existing
            && (entry.kind != "file" || entry.bytes != Some(total))
        {
            return Err(MISMATCH.into());
        }

        input.rewind().map_err(|_| READ_ERROR)?;
        let mut data = vec![0; total.min(CHUNK_SIZE) as usize];
        let mut hash = Sha256::new();
        let mut blocks = Vec::new();
        let mut offset = 0;
        while offset < total {
            let size = (total - offset).min(CHUNK_SIZE) as usize;
            let block = &mut data[..size];
            input.read_exact(block).map_err(|_| READ_ERROR)?;
            hash.update(&*block);
            if existing.is_none() && total > CHUNK_SIZE {
                blocks.push(Sha256::digest(&*block));
            }
            offset += size as u64;
            if !progress("读取", offset, total) {
                return Err(CANCELLED.into());
            }
        }
        let digest = hex::encode(hash.finalize());

        if existing.is_none() {
            if total <= CHUNK_SIZE {
                if !progress("上传", 0, total) {
                    return Err(CANCELLED.into());
                }
                let response: Value = self.call(
                    json!({"op":"upload","path":path,"data":STANDARD.encode(&data)}),
                    &|| !progress("上传", 0, total),
                )?;
                if response["bytes"].as_u64() != Some(total) {
                    return Err(INVALID.into());
                }
            } else {
                // 服务端将 id、路径和长度共同作为续传标识。内容改变后不复用旧分块。
                let part = |offset: u64, bytes: Option<&[u8]>| -> Result<u64, String> {
                    let response: Value = self.call(
                        json!({"op":"part","path":path,"id":digest,"total":total,
                            "offset":offset,"data":bytes.map(|b| STANDARD.encode(b))}),
                        &|| !progress("上传", offset, total),
                    )?;
                    response["offset"].as_u64().ok_or_else(|| INVALID.into())
                };
                let mut offset = part(0, None)?;
                if offset > total {
                    return Err(INVALID.into());
                }
                let start = offset / CHUNK_SIZE;
                input
                    .seek(SeekFrom::Start(start * CHUNK_SIZE))
                    .map_err(|_| READ_ERROR)?;
                // 已写完但上次发布失败时，以空尾块重新请求原子发布。
                if offset == total {
                    if part(offset, Some(&[]))? != total {
                        return Err(INVALID.into());
                    }
                } else {
                    for (index, expected) in blocks.iter().enumerate().skip(start as usize) {
                        if !progress("上传", offset, total) {
                            return Err(CANCELLED.into());
                        }
                        let base = index as u64 * CHUNK_SIZE;
                        let size = (total - base).min(CHUNK_SIZE) as usize;
                        let block = &mut data[..size];
                        input.read_exact(block).map_err(|_| READ_ERROR)?;
                        if &Sha256::digest(&*block) != expected {
                            return Err("本地文件已更改，请重新上传".into());
                        }
                        offset = part(offset, Some(&block[(offset - base) as usize..]))?;
                        if offset != base + size as u64 {
                            return Err("服务端上传进度不匹配，请重试".into());
                        }
                    }
                }
            }
            if !progress("上传", total, total) {
                return Err(CANCELLED.into());
            }
        }
        self.verify_remote(path, &digest, progress)?;
        Ok(digest)
    }

    /// 清理本地副本前重新读取远端，复核版本、分块长度及内容。
    pub fn verify_remote(
        &self,
        path: &str,
        digest: &str,
        progress: &dyn Fn(&str, u64, u64) -> bool,
    ) -> Result<(), String> {
        let limit = file_limit(path)?;
        let mut expected = [0; 32];
        hex::decode_to_slice(digest, &mut expected).map_err(|_| "文件校验值无效")?;
        let mut version = None;
        let mut hash = Sha256::new();
        let mut offset = 0;
        let mut total = 1;
        loop {
            let cancelled = || !progress("校验", offset, total);
            if cancelled() {
                return Err(CANCELLED.into());
            }
            let chunk: Chunk = self.call(
                json!({"op":"range","path":path,"offset":offset}),
                &cancelled,
            )?;
            if chunk.total > limit {
                return Err(MISMATCH.into());
            }
            total = chunk.total;
            let bytes = chunk.decode(offset, &mut version)?;
            hash.update(&bytes);
            offset += bytes.len() as u64;
            if offset == total {
                break;
            }
        }
        if !progress("校验", total, total) {
            return Err(CANCELLED.into());
        }
        if hash.finalize()[..] != expected {
            return Err(MISMATCH.into());
        }
        Ok(())
    }
}
