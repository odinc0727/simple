-- =============================================================================
-- 0027（notification）把 inbox 登记到平台维护注册表（任务状态 ops.inbox_status、14 天清理 ops.run_retention）
-- requires: platform/0027_maintenance_registry
-- =============================================================================
SET ROLE app_owner;
SELECT ops.register_inbox('notification_svc', 'notification_svc.inbox');
