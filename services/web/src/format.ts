/**
 * 纯函数（无 React / Apollo 依赖），便于在 Node 里直接单测（test/format.test.ts，node --test 原生类型擦除）。
 *   Node 类型擦除：https://nodejs.org/api/typescript.html
 */

/** 金额：分 → “¥12.34”。后端金额统一用整数分（见 contracts/proto 的约定），只在展示时换算 */
export const yuan = (cents: number): string => `¥${(cents / 100).toFixed(2)}`;

/** 订单的终态：到达后前端停止轮询订单详情（状态机见 services/order/migrations 中的 tg_validate_status_transition） */
const FINAL = new Set(['paid', 'cancelled', 'completed']);
export const isFinalStatus = (status: string): boolean => FINAL.has(status);
