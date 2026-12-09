/** Compile-checked SDK usage sketches, not executable/packaged plugins. */
import type { PluginContext, ResourceRef, DocumentHandle } from '../packages/contracts/src/index';
// Explorer and file manager communicate through stable references, not widget imports.
export async function explorerOpenFolder(ctx: PluginContext, folder: ResourceRef): Promise<void> {
  await ctx.views.open('file-manager', { resource: { ...folder } });
}
export async function fileManagerOpenFile(ctx: PluginContext, file: ResourceRef): Promise<void> {
  const documents = await ctx.services.get('xingxun.documents@2');
  const handle = await documents.open(file);
  await ctx.views.open('text-editor', { documentId: handle.documentId });
}
export async function editorSave(ctx: PluginContext, handle: DocumentHandle, operationKey: string): Promise<void> {
  const documents = await ctx.services.get('xingxun.documents@2');
  const snapshot = await documents.snapshot(handle);
  if (!snapshot.resource.revision) throw new Error('Resolve initial revision before save');
  await documents.save(handle, snapshot.resource.revision, { idempotencyKey: operationKey });
  // The core owns the document and task; saving does not close the view.
}
