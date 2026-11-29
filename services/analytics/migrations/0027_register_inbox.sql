-- =============================================================================
-- 0027（analytics）把 inbox 登记到平台维护注册表（任务状态 ops.inbox_status、14 天清理 ops.run_retention）
-- requires: platform/0027_maintenance_registry
-- =============================================================================
-- 保留 14 天 = 2 × Kafka 主题保留期（7 天）：回放窗口内的重复事件仍能被 event_id 去重。
SET ROLE app_owner;
SELECT ops.register_inbox('analytics_svc', 'analytics_svc.inbox', interval '14 days');
