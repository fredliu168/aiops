//! Separate the public client API from the loopback-only management website.
use axum::Router;
use std::{env, io, net::SocketAddr};

fn local_address(value: &str) -> io::Result<SocketAddr> {
    let address: SocketAddr = value.parse().map_err(|_| io::Error::other("WEB_LISTEN 必须是本机回环 IP 和端口，例如 127.0.0.1:8011"))?;
    if !address.ip().is_loopback() {
        return Err(io::Error::other("Web 管理界面只允许绑定本机回环地址"));
    }
    Ok(address)
}

pub(super) async fn serve(api: Router, website: Router) -> io::Result<()> {
    let api_address = env::var("LISTEN").unwrap_or_else(|_| "127.0.0.1:8010".into());
    let web_address = env::var("WEB_LISTEN").unwrap_or_else(|_| "127.0.0.1:8011".into());
    // Validate before opening either listener. An empty value disables the site.
    let local = if web_address.is_empty() { None } else { Some(local_address(&web_address)?) };
    let api_listener = tokio::net::TcpListener::bind(&api_address).await?;
    eprintln!("Client API listening on {}", api_listener.local_addr()?);
    if let Some(local) = local {
        let web_listener = tokio::net::TcpListener::bind(local).await?;
        eprintln!("Local management website: http://{}", web_listener.local_addr()?);
        tokio::try_join!(
            async { axum::serve(api_listener, api).await },
            async { axum::serve(web_listener, website).await },
        )?;
    } else {
        axum::serve(api_listener, api).await?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn website_cannot_bind_public_or_private_network_interfaces() {
        for address in ["0.0.0.0:8011", "[::]:8011", "192.168.1.1:8011", "159.223.89.150:8011", "localhost:8011", "invalid"] {
            assert!(local_address(address).is_err(), "{address}");
        }
        for address in ["127.0.0.1:8011", "127.0.0.2:0", "[::1]:8011"] {
            assert!(local_address(address).is_ok(), "{address}");
        }
    }
}
