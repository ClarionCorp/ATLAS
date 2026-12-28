import chalk from 'chalk';

export type LogLevel = 'verbose' | 'debug' | 'info' | 'warn' | 'error' | 'success';


export function appLogger(
  name: string,
  minLevel: LogLevel = (process.env.LOG_LEVEL?.toLowerCase() as LogLevel) || 'info'
) {
  const levels: LogLevel[] = ['verbose', 'debug', 'info', 'warn', 'error', 'success']
  const levelColor: Record<LogLevel, (txt: string) => string> = {
    verbose: chalk.magenta,
    debug: chalk.gray,
    info: chalk.cyan,
    warn: chalk.yellow,
    error: chalk.red,
    success: chalk.green,
  }

  const minIndex = levels.indexOf(minLevel)

  const paddedPrefix = `[${name}]`.padEnd(20)
  const formatLevel = (level: LogLevel) => {
    const raw = `[${level.toUpperCase()}]`.padEnd(12)
    return levelColor[level](raw)
  }

  const log = (level: LogLevel, message: any, ...args: any[]) => {
    if (levels.indexOf(level) < minIndex) return;

    const tag = formatLevel(level);
    const prefix = chalk.gray(paddedPrefix);

    // If debug, make message and args gray
    const isDebug = level === 'debug';
    const format = (x: any) =>
      typeof x === 'string' ? chalk.gray(x) : x;

    const msg = isDebug ? format(message) : message;
    const rest = isDebug ? args.map(format) : args;

    console.log(`${prefix} ${tag}`, msg, ...rest);
  };

  return {
    verbose: (msg: any, ...a: any[]) => log('verbose', msg, ...a),
    debug:   (msg: any, ...a: any[]) => log('debug',   msg, ...a),
    info:    (msg: any, ...a: any[]) => log('info',    msg, ...a),
    warn:    (msg: any, ...a: any[]) => log('warn',    msg, ...a),
    error:   (msg: any, ...a: any[]) => log('error',   msg, ...a),
    success: (msg: any, ...a: any[]) => log('success', msg, ...a),
  }
}