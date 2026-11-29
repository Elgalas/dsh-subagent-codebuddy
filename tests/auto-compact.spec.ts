/** `--autocompact` 取值解析与 argv/窗口覆盖的回归。 */
import { describe, expect, it } from 'vitest'
import { autoCompactArgs, contextWindowOverride, parseAutoCompactWindow } from '../src/auto-compact.ts'

describe('auto-compact window', () => {
  it('空值与 auto 分别按未配置、跟随模型窗口处理', () => {
    expect(parseAutoCompactWindow(undefined)).toEqual({ kind: 'unset' })
    expect(parseAutoCompactWindow('  ')).toEqual({ kind: 'unset' })
    expect(parseAutoCompactWindow('AUTO')).toEqual({ kind: 'auto' })
    expect(autoCompactArgs('')).toEqual([])
    expect(autoCompactArgs('auto')).toEqual(['--autocompact', 'auto'])
    expect(contextWindowOverride('auto')).toBeUndefined()
  })

  it('数字与 k/m 后缀解析为 token 数并向下取整', () => {
    expect(parseAutoCompactWindow('400000')).toEqual({ kind: 'tokens', value: 400_000 })
    expect(parseAutoCompactWindow('400k')).toEqual({ kind: 'tokens', value: 400_000 })
    expect(parseAutoCompactWindow('0.5m')).toEqual({ kind: 'tokens', value: 500_000 })
    expect(parseAutoCompactWindow('100.9k')).toEqual({ kind: 'tokens', value: 100_900 })
  })

  it('clamp 到 100k–1M，非法值按未配置处理', () => {
    expect(parseAutoCompactWindow('1k')).toEqual({ kind: 'tokens', value: 100_000 })
    expect(parseAutoCompactWindow('9m')).toEqual({ kind: 'tokens', value: 1_000_000 })
    expect(parseAutoCompactWindow('abc')).toEqual({ kind: 'unset' })
    expect(parseAutoCompactWindow('-1')).toEqual({ kind: 'unset' })
  })

  it('argv 与 dsh 窗口覆盖来自同一份解析结果', () => {
    expect(autoCompactArgs(' 400K ')).toEqual(['--autocompact', '400000'])
    expect(contextWindowOverride(' 400K ')).toBe(400_000)
    expect(contextWindowOverride('')).toBeUndefined()
  })
})
