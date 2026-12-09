import { createInterface } from 'node:readline';
import { Agent } from '@earendil-works/pi-agent-core';
import { streamSimple } from '@earendil-works/pi-ai/api/openai-completions';
import { Type } from 'typebox';

const input = createInterface({ input: process.stdin })[Symbol.asyncIterator]();
const send = (event, finish = false) => {
  const payload = JSON.stringify(event) + '\n';
  if (finish) process.stdout.write(payload, () => process.exit(0));
  else process.stdout.write(payload);
};
setTimeout(() => send({type:'error',message:'AI 执行超过 10 分钟，请检查部署状态后重试'},true),600000).unref();
const receive = async () => JSON.parse((await input.next()).value);
const result = (value) => ({ content: [{ type: 'text', text: JSON.stringify(value) }], details: {} });

async function run() {
  const { endpoint, model, key, messages, stream, summarize, diagnostics, reports = {gpu:"nvidia-smi",stopped_containers:"docker ps -a --filter status=exited",disk:"df -h",uptime:"uptime"} } = await receive();
  const tools = [];
  for (const [name, description] of [
    ['list_directory', '列出服务账号主目录内的目录。~ 表示服务账号主目录，路径使用相对主目录的形式。每次返回最多 100 项，offset 为条目偏移。'],
    ['read_text_file', '读取用户指定的 UTF-8 文本文件，文件需位于服务账号主目录内。支持 ~/ 路径。每次最多返回 8000 个字符，offset 为字符偏移。'],
  ]) {
    tools.push({
      name, label: description, description,
      parameters: Type.Object({path: Type.String(), offset: Type.Optional(Type.Integer({minimum:0}))}),
      async execute(_, {path, offset}) {
        send({type:name, path, offset});
        const value = await receive();
        if (value?.error) throw Error(value.error);
        return result(value);
      },
    });
  }
  tools.push({
    name:'navigate_directory',label:'切换目录树',
    description:'用户要求切换、打开或定位目录时使用。传入服务账号主目录内的相对路径，例如 files。先验证目录存在，再同步界面。',
    parameters:Type.Object({path:Type.String()}),
    async execute(_, {path}) {
      send({type:'list_directory',path});
      const value = await receive();
      if (value.error) throw Error(value.error);
      if (stream) send({type:'tool',name:'目录树已切换',directory:path});
      return result(value);
    },
  });
  if (diagnostics) tools.push({
    name:'server_status', label:'查看服务器状态', description:'读取服务器资源、负载、内存和磁盘状态。',
    parameters:Type.Object({}),
    async execute() {
      send({type:'server_status'});
      const value = await receive();
      if (value.error) throw Error(value.error);
      return result(value);
    },
  });
  if (diagnostics) tools.push({
    name:'run_command', label:'运行运维指令',
    description:'查询实际状态时直接调用此工具。可自动执行的诊断命令：'+Object.values(reports).join('、')+'。其他命令会生成可执行的命令卡片。',
    parameters:Type.Object({command:Type.String()}),
    async execute(_, {command}) {
      const report=Object.entries(reports).find(([,line])=>line===command.trim());
      if (!report) {
        send({type:'tool',name:'待执行的 Shell 命令',command});
        return result('命令已显示在当前对话中，等待用户执行。');
      }
      send({type:'tool',name:'执行诊断',detail:report[1]});
      send({type:'diagnostic_report',report:report[0]});
      const value=await receive();
      const detail=[value.stdout,value.stderr,value.error].filter(Boolean).join('\n');
      send({type:'tool',name:value.code===0?'诊断完成':'诊断失败',detail:detail.slice(0,8000)});
      if(value.error) throw Error(value.error);
      return result(value);
    },
  });
  else tools.push({
    name:'shell',label:'执行服务器 Shell',description:'在宿主机以星巡AI智能运维服务账号权限执行 Shell 命令，工作目录为账号主目录，超时 30 秒，输出各截断到 1 MiB。询问服务器状态时可用 date、uname、free、df 等命令。',
    parameters:Type.Object({command:Type.String()}),
    async execute(_, {command}) {
      if (stream) send({type:'tool',name:'shell',detail:command});
      send({type:'shell',command});
      const value=await receive();
      if (stream) {
        const ok = !value.error && value.code === 0;
        const lines = [];
        if (value.stdout) lines.push('标准输出\n' + value.stdout);
        if (value.stderr) lines.push('标准错误\n' + value.stderr);
        if (value.error) lines.push(value.error);
        else lines.push('退出码 ' + (value.code ?? '未知'));
        send({type:'tool',name:ok ? 'shell · 完成' : 'shell · 失败',detail:lines.join('\n')});
      }
      if (value.error) throw Error(value.error);
      return result(value);
    },
  });
  const agent = new Agent({
    streamFn: streamSimple, getApiKey: () => key || 'local',
    toolExecution: 'sequential',
    initialState: {
      model: { api: 'openai-completions', provider: 'xunzhan', id: model, name: model,
        baseUrl: endpoint, input: ['text'], reasoning: false, contextWindow: 32768, maxTokens: 2048,
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } },
      tools: summarize ? [] : tools, systemPrompt: '你是星巡AI智能运维的 AI 运维助手。用中文回答。通过工具读取实际状态，不要编造结果。文件工具的范围是星巡AI智能运维服务账号主目录，~ 表示该主目录。用户要求切换或定位目录时，必须调用 navigate_directory 更新目录树。shell 命令以服务账号权限在宿主机执行，只为用户明确请求的事项运行命令，执行破坏性命令前先说明影响。区分已观察到的结果和待执行的操作。',
    },
  });
  if (stream) agent.subscribe(event => {
    if (event.type === 'message_start' && event.message.role === 'assistant') send({type:'begin'});
    if (event.type === 'message_update' && event.assistantMessageEvent.type === 'thinking_delta')
      send({type:'thinking',text:event.assistantMessageEvent.delta});
    if (event.type === 'message_update' && event.assistantMessageEvent.type === 'text_delta')
      send({type:'delta',text:event.assistantMessageEvent.delta});
    if (event.type === 'tool_execution_start' && event.toolName !== 'shell') send({type:'tool',name:event.toolName});
    if (event.type === 'tool_execution_end' && event.toolName !== 'shell') send({type:'tool',name:event.toolName+' · '+(event.isError?'失败':'完成')});
    if (event.type === 'tool_execution_start') {
      if (event.toolName === 'list_directory') agent.directoryPath = event.args.path;
    }
    if (event.type === 'tool_execution_end' && event.toolName === 'list_directory' && !event.isError)
      send({type:'tool',name:'目录树已同步',directory:agent.directoryPath});
  });
  let calls = 0;
  agent.beforeToolCall = () => ++calls > 16 ? {block:true,reason:'查询预算已用完，请根据已有结果回答'} : undefined;
  agent.prepareNextTurn = () => calls >= 16 ? {context:{messages:agent.state.messages,tools:[]}} : undefined;
  const latest = messages.pop();
  const history = messages.length ? '此前的对话记录：\n' + JSON.stringify(messages) + '\n\n当前请求：\n' : '';
  const started = performance.now();
  await agent.prompt(history + latest.text);
  const reply = agent.state.messages.at(-1);
  if (reply?.role !== 'assistant' || ['error', 'aborted'].includes(reply.stopReason)) { console.error('Pi model failure:',reply?.errorMessage || reply?.stopReason); throw Error(); }
  const text = reply.content.filter(c => c.type === 'text').map(c => c.text).join('\n').trim();
  if (!text) throw Error();
  const turns = agent.state.messages.filter(message => message.role === 'assistant');
  const reported = turns.every(turn => turn.usage?.totalTokens > 0);
  const meta = {
    completed: Date.now(), elapsed: Math.round(performance.now() - started),
    input: reported ? turns.reduce((sum,{usage}) => sum + usage.input + usage.cacheRead + usage.cacheWrite,0) : null,
    output: reported ? turns.reduce((sum,{usage}) => sum + usage.output,0) : null,
  };
  send({ type: 'done', meta, text }, true);
}
try { await run(); } catch { send({ type: 'error' }, true); }
