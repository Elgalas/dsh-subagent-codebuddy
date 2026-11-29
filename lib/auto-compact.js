export const AUTO_COMPACT_MIN = 100_000;
export const AUTO_COMPACT_MAX = 1_000_000;
/** 解析设置值；未配置或非法一律按未配置处理（不阻断会话）。 */
export function parseAutoCompactWindow(input) {
    const value = (input ?? '').trim().toLowerCase();
    if (value === '')
        return { kind: 'unset' };
    if (value === 'auto')
        return { kind: 'auto' };
    const match = /^(\d+(?:\.\d+)?)(k|m)?$/.exec(value);
    if (match === null)
        return { kind: 'unset' };
    const factor = match[2] === 'k' ? 1_000 : match[2] === 'm' ? 1_000_000 : 1;
    const tokens = Math.floor(Number(match[1]) * factor);
    if (!Number.isFinite(tokens) || tokens <= 0)
        return { kind: 'unset' };
    return {
        kind: 'tokens',
        value: Math.min(AUTO_COMPACT_MAX, Math.max(AUTO_COMPACT_MIN, tokens)),
    };
}
/** 追加给 CodeBuddy CLI 的 argv 片段；未配置时为空。 */
export function autoCompactArgs(input) {
    const parsed = parseAutoCompactWindow(input);
    if (parsed.kind === 'unset')
        return [];
    return ['--autocompact', parsed.kind === 'auto' ? 'auto' : String(parsed.value)];
}
/** dsh 侧上下文窗口覆盖；`auto`/未配置时返回 undefined，继续用目录上报的窗口。 */
export function contextWindowOverride(input) {
    const parsed = parseAutoCompactWindow(input);
    return parsed.kind === 'tokens' ? parsed.value : undefined;
}
