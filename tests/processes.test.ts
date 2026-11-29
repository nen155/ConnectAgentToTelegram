import { agentProcessMatchers, isProcessAlive, ProcessRegistry } from '../src/core/processRegistry';
import {
  formatProcessList,
  isDelayQuestion,
  isProcessListQuestion,
  parseStopIntent
} from '../src/telegram/bot';
import { runCommand } from '../src/util/process';

const startedAt = Date.now() - 12 * 60 * 1000;

describe('ProcessRegistry', () => {
  it('registra, lista en orden de arranque y quita por pid', () => {
    const registry = new ProcessRegistry();
    registry.add({ pid: 20, agent: 'devin', label: 'Devin', prompt: 'segunda', startedAt: startedAt + 5000 });
    registry.add({ pid: 10, agent: 'devin', label: 'Devin', prompt: 'primera', startedAt });

    expect(registry.list().map((item) => item.pid)).toEqual([10, 20]);
    expect(registry.list()[0]?.source).toBe('bridge');

    registry.remove(10);
    expect(registry.list().map((item) => item.pid)).toEqual([20]);
    expect(registry.get(10)).toBeUndefined();
  });

  it('empareja por ruta el binario absoluto y por nombre el que esta en el PATH', () => {
    const matchers = agentProcessMatchers([
      'C:\\Users\\NeN\\AppData\\Local\\devin\\cli\\bin\\devin.exe',
      'opencode'
    ]);

    // Devin va por ruta: asi no se confunde con Devin.exe (la app de escritorio).
    expect(matchers.paths).toEqual(['c:\\users\\nen\\appdata\\local\\devin\\cli\\bin\\devin.exe']);
    expect(matchers.names).toContain('opencode');
    expect(matchers.names).toContain('opencode.exe');
    expect(matchers.names).not.toContain('devin.exe');
  });
});

describe('isProcessAlive', () => {
  it('reconoce el proceso actual y descarta pids inexistentes', () => {
    expect(isProcessAlive(process.pid)).toBe(true);
    expect(isProcessAlive(999_999)).toBe(false);
    expect(isProcessAlive(0)).toBe(false);
  });
});

describe('runCommand con nietos', () => {
  it('resuelve aunque un nieto herede los pipes del CLI', async () => {
    // El nieto hereda stdout/stderr: sin la salida por `exit`, `close` no llegaria nunca
    // y la orden se quedaria "Trabajando" para siempre.
    const script = [
      "const { spawn } = require('node:child_process');",
      "spawn(process.execPath, ['-e', 'setTimeout(() => {}, 15000)'], { detached: true, stdio: ['ignore', 'inherit', 'inherit'] }).unref();",
      "console.log('listo');"
    ].join('\n');

    const started = Date.now();
    const result = await runCommand(process.execPath, ['-e', script], { timeoutMs: 20_000 });

    expect(result.stdout).toContain('listo');
    expect(Date.now() - started).toBeLessThan(8_000);
  }, 20_000);
});

describe('isDelayQuestion', () => {  it('reconoce las preguntas por la lentitud', () => {
    expect(isDelayQuestion('¿por qué tarda tanto?')).toBe(true);
    expect(isDelayQuestion('por que tarda tanto')).toBe(true);
    expect(isDelayQuestion('esta tardando mucho')).toBe(true);
    expect(isDelayQuestion('qué está haciendo')).toBe(true);
  });

  it('no secuestra ordenes normales ni mensajes largos', () => {
    expect(isDelayQuestion('arregla el login')).toBe(false);
    expect(
      isDelayQuestion('revisa por que tarda tanto el arranque del servicio y documenta el resultado')
    ).toBe(false);
  });
});

describe('isProcessListQuestion', () => {
  it('reconoce las formas de pedir el listado', () => {
    expect(isProcessListQuestion('qué procesos hay')).toBe(true);
    expect(isProcessListQuestion('que procesos estan corriendo')).toBe(true);
    expect(isProcessListQuestion('cuantos procesos hay en curso')).toBe(true);
    expect(isProcessListQuestion('lista los procesos')).toBe(true);
    expect(isProcessListQuestion('muéstrame los procesos en curso')).toBe(true);
    expect(isProcessListQuestion('dime que procesos hay')).toBe(true);
    expect(isProcessListQuestion('procesos en curso')).toBe(true);
    expect(isProcessListQuestion('qué tienes en curso')).toBe(true);
    expect(isProcessListQuestion('hay algún proceso corriendo')).toBe(true);
  });

  it('no secuestra ordenes que hablen de procesos', () => {
    expect(isProcessListQuestion('arregla el proceso de login')).toBe(false);
    expect(isProcessListQuestion('revisa los procesos en curso del servidor y arregla el fallo')).toBe(false);
    expect(isProcessListQuestion('el proceso de arranque va lento, optimizalo')).toBe(false);
    expect(isProcessListQuestion('para el proceso 1234')).toBe(false);
  });
});

describe('parseStopIntent', () => {
  it('reconoce el pid explicito', () => {
    expect(parseStopIntent('para el proceso 1234')).toEqual({ kind: 'pid', pid: 1234 });
    expect(parseStopIntent('deten el proceso 4321')).toEqual({ kind: 'pid', pid: 4321 });
    expect(parseStopIntent('mata pid 5678')).toEqual({ kind: 'pid', pid: 5678 });
    expect(parseStopIntent('para 12345')).toEqual({ kind: 'pid', pid: 12345 });
    expect(parseStopIntent('kill 4321')).toEqual({ kind: 'pid', pid: 4321 });
  });

  it('reconoce ordinales, incluidos ultimo y penultimo', () => {
    expect(parseStopIntent('para el primero')).toEqual({ kind: 'ordinal', index: 0 });
    expect(parseStopIntent('deten la segunda')).toEqual({ kind: 'ordinal', index: 1 });
    expect(parseStopIntent('para el ultimo proceso')).toEqual({ kind: 'ordinal', index: -1 });
    expect(parseStopIntent('mata el penultimo')).toEqual({ kind: 'ordinal', index: -2 });
  });

  it('reconoce todos', () => {
    expect(parseStopIntent('para todos los procesos')).toEqual({ kind: 'all' });
    expect(parseStopIntent('deten todas las tareas')).toEqual({ kind: 'all' });
    expect(parseStopIntent('para los procesos')).toEqual({ kind: 'all' });
    expect(parseStopIntent('paralos')).toEqual({ kind: 'all' });
  });

  it('reconoce el nombre despues de de/del/llamado', () => {
    expect(parseStopIntent('para el proceso de devin')).toEqual({ kind: 'name', filter: 'devin' });
    expect(parseStopIntent('deten la tarea del login')).toEqual({ kind: 'name', filter: 'login' });
    expect(parseStopIntent('mata el proceso llamado build')).toEqual({ kind: 'name', filter: 'build' });
  });

  it('reconoce la forma sin referencia', () => {
    expect(parseStopIntent('para el proceso')).toEqual({ kind: 'unspecified' });
    expect(parseStopIntent('deten esta tarea')).toEqual({ kind: 'unspecified' });
    expect(parseStopIntent('cancela la orden')).toEqual({ kind: 'unspecified' });
    expect(parseStopIntent('matalo')).toEqual({ kind: 'unspecified' });
  });

  it('no secuestra ordenes normales', () => {
    expect(parseStopIntent('para que el proceso funcione')).toBeNull();
    expect(parseStopIntent('arregla el proceso de login')).toBeNull();
    expect(parseStopIntent('reinicia el proceso del servidor')).toBeNull();
    expect(parseStopIntent('para el 12')).toBeNull();
    expect(parseStopIntent('mata el proceso de devin que esta colgado')).toBeNull();
    expect(
      parseStopIntent(
        'para el proceso que arregla el login porque se quedo colgado y ahora no responde el servidor'
      )
    ).toBeNull();
  });
});

describe('formatProcessList', () => {
  it('lista pid, agente y tiempo, y marca los procesos externos', () => {
    const text = formatProcessList(
      [
        { pid: 1234, agent: 'devin', label: 'Devin', prompt: 'arregla el login', startedAt, source: 'bridge' },
        {
          pid: 5678,
          agent: 'opencode',
          label: 'opencode',
          prompt: '',
          startedAt: startedAt + 10 * 60 * 1000,
          source: 'external',
          commandLine: 'opencode run "algo"'
        }
      ],
      Date.now()
    );

    expect(text).toContain('PID 1234');
    expect(text).toContain('12m');
    expect(text).toContain('arregla el login');
    expect(text).toContain('fuera del puente');
    expect(text).toContain('opencode run');
  });

  it('dice claramente cuando no hay nada en marcha', () => {
    expect(formatProcessList([], Date.now())).toContain('No hay ningun proceso');
  });
});
