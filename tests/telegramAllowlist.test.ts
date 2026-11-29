import type { AppConfig } from '../src/config';
import type { CommandBridge } from '../src/core/bridge';
import { KeyedQueue } from '../src/core/taskQueue';
import { SessionStore } from '../src/core/sessionStore';
import { createLogger } from '../src/logger';
import { ReplyRouteStore } from '../src/telegram/replyRoutes';
import { createTelegramBot } from '../src/telegram/bot';

type BotInstance = ReturnType<typeof createTelegramBot>;
type TelegramUpdate = Parameters<BotInstance['handleUpdate']>[0];

function makeConfig(allowed: number[]): AppConfig {
  const scripts = { desktop: 'd.ps1', terminal: 't.ps1' };
  return {
    telegram: { token: '123:token-de-prueba', allowedUserIds: allowed },
    agent: {
      name: 'devin',
      label: 'Devin',
      workdir: '.',
      projectName: 'mi-proyecto',
      timeoutMs: 1000,
      continuity: 'auto',
      route: 'auto'
    },
    agents: {
      devin: { bin: 'devin', permissionMode: 'dangerous', extraArgs: [], sessionsDb: 'sessions.db', windowSuffix: ' - Devin', scripts },
      opencode: { bin: 'opencode', skipPermissions: true, extraArgs: [], sessionsDb: 'opencode.db', windowSuffix: ' - Devin', terminalPattern: 'opencode', scripts },
      codex: { bin: 'codex', fullAuto: true, skipGitRepoCheck: true, extraArgs: [], sessionsDir: 'codex', windowSuffix: ' - Devin', terminalPattern: 'codex', scripts },
      claude: { bin: 'claude', permissionMode: 'bypassPermissions', extraArgs: [], projectsDir: 'claude', windowSuffix: ' - Devin', terminalPattern: 'claude', scripts },
      openai: { baseUrl: 'https://api.openai.com/v1', model: 'gpt-4o-mini' }
    },
    whisper: { bin: 'w', model: 'm', language: 'es', threads: 1, timeoutMs: 1000 },
    tts: { enabled: false, rate: 0, maxChars: 100 },
    ffmpegBin: 'ffmpeg',
    paths: { data: '.', tmp: '.', sessionsFile: 's.json', logFile: 'l.log', ttsScript: 's.ps1', statusFile: 'st.json', replyRoutesFile: 'rr.json', sendToDesktopScript: 'd.ps1', sendToTerminalScript: 't.ps1' },
    logLevel: 'error',
    summaryLanguage: '',
    mockMode: false
  };
}

function textUpdate(userId: number, text: string): TelegramUpdate {
  return {
    update_id: 1,
    message: {
      message_id: 1,
      date: 1,
      chat: { id: userId, type: 'private', first_name: 'Prueba' },
      from: { id: userId, is_bot: false, first_name: 'Prueba' },
      text
    }
  } as TelegramUpdate;
}

async function runUpdate(allowed: number[], update: TelegramUpdate) {
  const sent: string[] = [];
  const bridge = {
    handlePrompt: jest.fn(async () => undefined),
    handleVoice: jest.fn(async () => undefined),
    listProcesses: jest.fn(async () => [
      {
        pid: 4321,
        agent: 'devin',
        label: 'Devin',
        prompt: 'arregla el login',
        startedAt: Date.now() - 60_000,
        source: 'bridge' as const
      }
    ]),
    stopProcess: jest.fn(async () => ({ stopped: true }))
  } as unknown as CommandBridge;

  const bot = createTelegramBot({
    config: makeConfig(allowed),
    bridge,
    agent: {
      name: 'devin',
      label: 'Devin',
      cli: { run: jest.fn() },
      sessions: null,
      desktop: null
    },
    store: new SessionStore('no-se-usa.json'),
    queue: new KeyedQueue(),
    logger: createLogger({ level: 'error' }),
    replyRoutes: new ReplyRouteStore('rr.json')
  });

  bot.botInfo = { id: 123, is_bot: true, first_name: 'Puente', username: 'puente_bot' } as typeof bot.botInfo;

  bot.api.config.use(async (_prev, _method, payload) => {
    const text = (payload as { text?: string }).text;
    if (text) sent.push(text);
    return { ok: true, result: true } as never;
  });

  await bot.handleUpdate(update);
  return { sent, bridge };
}

describe('allowlist de Telegram', () => {
  it('sin allowlist solo devuelve el user id y no ejecuta nada', async () => {
    const { sent, bridge } = await runUpdate([], textUpdate(999, 'borra todo'));

    expect(sent.join(' ')).toContain('Tu user id es 999');
    expect(bridge.handlePrompt).not.toHaveBeenCalled();
  });

  it('rechaza a un usuario que no esta en la lista', async () => {
    const { sent, bridge } = await runUpdate([111], textUpdate(999, 'borra todo'));

    expect(sent.join(' ')).toContain('No autorizado');
    expect(bridge.handlePrompt).not.toHaveBeenCalled();
  });

  it('deja pasar la orden del usuario autorizado', async () => {
    const { bridge } = await runUpdate([999], textUpdate(999, 'arregla el bug'));

    expect(bridge.handlePrompt).toHaveBeenCalledWith('999', 'arregla el bug', expect.any(Object), expect.any(Object));
  });

  it('ignora los comandos desconocidos sin ejecutarlos', async () => {
    const { bridge } = await runUpdate([999], textUpdate(999, '/comando-raro'));

    expect(bridge.handlePrompt).not.toHaveBeenCalled();
  });

  it('responde a la pregunta por la lentitud con los procesos en marcha', async () => {
    const { sent, bridge } = await runUpdate([999], textUpdate(999, '¿por qué tarda tanto?'));

    expect(bridge.handlePrompt).not.toHaveBeenCalled();
    expect(bridge.listProcesses).toHaveBeenCalled();
    expect(sent.join(' ')).toContain('PID 4321');
    expect(sent.join(' ')).toContain('Opciones:');
  });

  it('no lista procesos a un usuario no autorizado', async () => {
    const { sent, bridge } = await runUpdate([111], textUpdate(999, '¿por qué tarda tanto?'));

    expect(bridge.listProcesses).not.toHaveBeenCalled();
    expect(sent.join(' ')).toContain('No autorizado');
  });
});

describe('procesos por texto', () => {
  it('"que procesos hay" muestra el listado sin lanzar una orden', async () => {
    const { sent, bridge } = await runUpdate([999], textUpdate(999, 'qué procesos hay en curso'));

    expect(bridge.handlePrompt).not.toHaveBeenCalled();
    expect(bridge.listProcesses).toHaveBeenCalled();
    expect(sent.join(' ')).toContain('PID 4321');
  });

  it('"para el proceso 4321" detiene ese pid y ninguna orden llega al agente', async () => {
    const { sent, bridge } = await runUpdate([999], textUpdate(999, 'para el proceso 4321'));

    expect(bridge.stopProcess).toHaveBeenCalledWith(4321);
    expect(bridge.handlePrompt).not.toHaveBeenCalled();
    expect(sent.join(' ')).toContain('Detenido el proceso 4321');
  });

  it('"para el primero" detiene el primero de la lista', async () => {
    const { bridge } = await runUpdate([999], textUpdate(999, 'para el primero'));

    expect(bridge.stopProcess).toHaveBeenCalledWith(4321);
  });

  it('"para el proceso de devin" lo encuentra por nombre y lo detiene', async () => {
    const { bridge } = await runUpdate([999], textUpdate(999, 'para el proceso de devin'));

    expect(bridge.stopProcess).toHaveBeenCalledWith(4321);
  });

  it('"para el proceso de opencode" avisa si no coincide con nada', async () => {
    const { sent, bridge } = await runUpdate([999], textUpdate(999, 'para el proceso de opencode'));

    expect(bridge.stopProcess).not.toHaveBeenCalled();
    expect(sent.join(' ')).toContain('No encuentro ningun proceso');
  });

  it('"para el segundo" avisa si no hay tantos procesos', async () => {
    const { sent, bridge } = await runUpdate([999], textUpdate(999, 'para el segundo'));

    expect(bridge.stopProcess).not.toHaveBeenCalled();
    expect(sent.join(' ')).toContain('Solo hay 1 proceso');
  });

  it('"para todos los procesos" detiene todo lo listado', async () => {
    const { bridge } = await runUpdate([999], textUpdate(999, 'para todos los procesos'));

    expect(bridge.stopProcess).toHaveBeenCalledTimes(1);
    expect(bridge.stopProcess).toHaveBeenCalledWith(4321);
  });

  it('una orden que habla de procesos sigue llegando al agente', async () => {
    const { bridge } = await runUpdate(
      [999],
      textUpdate(999, 'revisa los procesos en curso del servidor y arregla el fallo')
    );

    expect(bridge.stopProcess).not.toHaveBeenCalled();
    expect(bridge.handlePrompt).toHaveBeenCalled();
  });
});
