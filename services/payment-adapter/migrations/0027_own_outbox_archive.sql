-- =============================================================================
-- 0027（payment）归档表 ops.payment_outbox_archive 移回 payment_svc.outbox_archive，并登记到平台维护注册表
-- requires: platform/0027_maintenance_registry
-- =============================================================================
-- payment-adapter（C）没有后台任务循环，outbox 归档一直由平台的保留维护完成；现在平台按注册表处理，
-- 不再写死 payment_svc 的表。表与各月分区一起移动，并改名为 outbox_archive / outbox_archive_pYYYYMM：
--   ops.ensure_monthly_partitions 按“<父表名>_pYYYYMM”判断分区是否已存在，父表改名后分区必须同步改名，
--   否则会再建一个范围重叠的分区而报错。
-- ALTER TABLE ... SET SCHEMA / RENAME：https://www.postgresql.org/docs/current/sql-altertable.html
-- =============================================================================
SET ROLE app_owner;

DO $$
DECLARE r record;
BEGIN
    IF to_regclass('ops.payment_outbox_archive') IS NOT NULL THEN
        FOR r IN SELECT c.relname FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
                  WHERE i.inhparent = 'ops.payment_outbox_archive'::regclass LOOP
            EXECUTE format('ALTER TABLE ops.%I SET SCHEMA payment_svc', r.relname);
            EXECUTE format('ALTER TABLE payment_svc.%I RENAME TO %I', r.relname,
                           regexp_replace(r.relname, '^payment_outbox_archive', 'outbox_archive'));
        END LOOP;
        ALTER TABLE ops.payment_outbox_archive SET SCHEMA payment_svc;
        ALTER TABLE payment_svc.payment_outbox_archive RENAME TO outbox_archive;
    END IF;
END
$$;
COMMENT ON TABLE payment_svc.outbox_archive IS '已投递的 payment_svc.outbox 行（平台 ops.run_retention 按注册表搬入，按月分区，保留 3 个整月）';

SELECT ops.register_outbox('payment_svc', 'payment_svc.outbox', 'payment_svc.outbox_archive', interval '1 day');
SELECT ops.register_partitioned('payment_svc.outbox_archive', 3, 3);
