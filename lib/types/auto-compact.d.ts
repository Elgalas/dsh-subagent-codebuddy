/**
 * CodeBuddy CLI `--autocompact` 取值的解析与 argv 拼装。
 *
 * 规则对齐 CLI 自己的 `parseAutoCompactWindowInput`（dist-server/codebuddy.js）：
 * - `auto`：跟随模型窗口；
 * - 数字，可带 k/m 后缀（如 `400000`、`400k`、`1m`、`0.4m`），向下取整；
 * - 最终 clamp 到 100k–1M；空串或非法值视为未配置。
 *
 * 同一份解析结果同时用于两处：给 CLI 传 `--autocompact`，以及给 dsh 覆盖
 * `resolveModel()` 的 `contextWindow`（让容量环显示的窗口与 CLI 触发压缩的窗口一致）。
 */
export type AutoCompactWindow = {
    readonly kind: 'unset';
} | {
    readonly kind: 'auto';
} | {
    readonly kind: 'tokens';
    readonly value: number;
};
export declare const AUTO_COMPACT_MIN = 100000;
export declare const AUTO_COMPACT_MAX = 1000000;
/** 解析设置值；未配置或非法一律按未配置处理（不阻断会话）。 */
export declare function parseAutoCompactWindow(input: string | undefined): AutoCompactWindow;
/** 追加给 CodeBuddy CLI 的 argv 片段；未配置时为空。 */
export declare function autoCompactArgs(input: string | undefined): string[];
/** dsh 侧上下文窗口覆盖；`auto`/未配置时返回 undefined，继续用目录上报的窗口。 */
export declare function contextWindowOverride(input: string | undefined): number | undefined;
