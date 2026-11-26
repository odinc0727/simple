/**
 * SQL 小工具（无外部依赖，便于单元测试）。
 */

/**
 * LIKE / ILIKE 模式转义：用户输入里的 % _ \ 按字面匹配（默认转义符是反斜杠）。
 *   https://www.postgresql.org/docs/19/functions-matching.html#FUNCTIONS-LIKE
 */
export const likeEscape = (q: string): string => q.replace(/[\\%_]/g, (c) => `\\${c}`);
