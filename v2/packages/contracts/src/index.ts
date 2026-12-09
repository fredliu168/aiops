/** Draft contracts only; no host, transport or sandbox implementation. */
export type Json = null | boolean | number | string | Json[] | { [key: string]: Json };
/** Wire decoders must additionally check canonical decimal and u64 range. */
export type U64Decimal = string;
export interface ResourceRef {
  readonly serverId: string;
  readonly resourceId: string;
  /** Display/association URI; never an authorization token. */
  readonly uri: string;
  readonly revision?: string;
}
export interface Disposable { dispose(): void | Promise<void> }
export interface DisposableScope { add<T extends Disposable>(item: T): T }
export interface PluginIdentity {
  readonly pluginId: string;
  readonly instanceId: string;
  readonly generation: number;
}
export interface ServiceDependency { serviceId: string; apiMajor: number }
export interface PluginManifest {
  schemaVersion: '2.0'; id: string; name: string; version: string;
  kind: 'ui' | 'worker' | 'server';
  runtime: 'webview' | 'worker' | 'wasi' | 'sidecar'; entry: string;
  engines: { kernel: string; pluginApi: string };
  permissions: Array<{ name: string; scope: 'workspace' | 'user-selected' | 'selected-servers' | 'own-instance' }>;
  stateVersion: number;
  imports?: ServiceDependency[]; exports?: ServiceDependency[];
  contributes?: {
    views?: Array<{ id: string; title: string; slot: 'window' | 'workspace' | 'sidebar' | 'panel' }>;
    commands?: Array<{ id: string; title: string }>;
  };
}
export interface RpcMeta { apiVersion: '2.0'; traceId?: string; timeoutMs?: number; idempotencyKey?: string }
export interface RpcRequest { jsonrpc: '2.0'; id: string; method: string; params: Record<string, Json>; meta: RpcMeta }
export interface RpcNotification { jsonrpc: '2.0'; method: string; params: Record<string, Json>; meta: RpcMeta }
export interface RpcSuccess { jsonrpc: '2.0'; id: string; result: Json; meta?: Partial<RpcMeta> }
export interface RpcError {
  jsonrpc: '2.0'; id: string | null;
  error: { code: number; message: string; data?: Record<string, Json> };
  meta?: Partial<RpcMeta>;
}
export type RpcMessage = RpcRequest | RpcNotification | RpcSuccess | RpcError;
export interface CallOptions { signal?: AbortSignal; timeoutMs?: number }
export interface MutationOptions extends CallOptions { idempotencyKey: string }
export interface TaskHandle { readonly taskId: string; readonly serverId: string }
export type TaskState = 'queued' | 'running' | 'cancelling' | 'cancelled' | 'succeeded' | 'failed' | 'unknown';
export interface TaskProgress {
  handle: TaskHandle; state: TaskState; bytesDone: U64Decimal;
  bytesTotal?: U64Decimal; rateBytesPerSecond?: number; elapsedMs: number;
}
export interface ResourceEntry {
  resource: ResourceRef; name: string; kind: 'directory' | 'file' | 'link' | 'virtual';
  size?: U64Decimal; icon?: string; capabilities: readonly string[];
}
export interface ResourcePage { entries: ResourceEntry[]; nextCursor: string | null; revision: string }
export interface ResourceProvider extends Disposable {
  readonly id: string;
  resolve(uri: string, options?: CallOptions): Promise<ResourceRef>;
  children(parent: ResourceRef, cursor?: string, options?: CallOptions): Promise<ResourcePage>;
}
export interface ResourcesService {
  list(parent: ResourceRef, cursor?: string, options?: CallOptions): Promise<ResourcePage>;
}
export interface FilesService {
  list(resource: ResourceRef, options?: CallOptions): Promise<ResourcePage>;
  /** Small content only; bulk transfer uses core-owned task handles. */
  write(resource: ResourceRef, contentBase64: string, expectedRevision: string, options: MutationOptions): Promise<TaskHandle>;
}
export interface DocumentHandle { readonly documentId: string }
export interface TextEdit { startUtf16: number; endUtf16: number; text: string }
export interface DocumentSnapshot {
  handle: DocumentHandle; resource: ResourceRef; version: number; text: string;
  dirty: boolean; encoding: string; lineEnding: 'lf' | 'crlf' | 'mixed';
}
export interface DocumentsService {
  open(resource: ResourceRef, options?: CallOptions): Promise<DocumentHandle>;
  snapshot(handle: DocumentHandle, options?: CallOptions): Promise<DocumentSnapshot>;
  applyEdits(handle: DocumentHandle, baseVersion: number, edits: readonly TextEdit[], options: MutationOptions): Promise<DocumentSnapshot>;
  save(handle: DocumentHandle, expectedRevision: string, options: MutationOptions): Promise<TaskHandle>;
}
export interface ServiceMap {
  'xingxun.resources@2': ResourcesService;
  'xingxun.files@2': FilesService;
  'xingxun.documents@2': DocumentsService;
}
export interface ViewState { stateVersion: number; data: Record<string, Json> }
export interface PluginContext {
  readonly identity: PluginIdentity;
  readonly subscriptions: DisposableScope;
  /** Returns a broker proxy; does not expose another plugin's implementation. */
  services: { get<K extends keyof ServiceMap>(service: K): Promise<ServiceMap[K]> };
  views: { open(viewId: string, input: Record<string, Json>): Promise<void> };
  state: { read(): Promise<ViewState | null>; write(state: ViewState): Promise<void> };
}
export interface PluginModule {
  activate(context: PluginContext): Promise<void>;
  prepareReload(reason: 'development' | 'upgrade' | 'recovery'): Promise<ViewState>;
  restoreState(snapshot: ViewState): Promise<void>;
  dispose(): Promise<void>;
}
export const STREAM_FRAME = {
  magic: 'AIO2', version: 1, headerBytes: 24, maxPayloadBytes: 65536,
  initialCreditBytes: 524288, maxCreditBytes: 16777216,
} as const;
export const STREAM_TYPE = { DATA: 1, WINDOW_UPDATE: 2, FIN: 3, RESET: 4 } as const;
export interface StreamHeader {
  type: (typeof STREAM_TYPE)[keyof typeof STREAM_TYPE]; flags: 0;
  channelId: number; sequence: bigint; payloadLength: number;
}
