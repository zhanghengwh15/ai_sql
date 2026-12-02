-- 业务名称：保定雨森工艺备件台账计算状态更新
-- 处理范围：cal_status = 1 且 modify_time 在最近 24 小时内的数据
-- 规则：material_group_code 命中指定物料组时 cal_status = 2，否则 cal_status = 3
UPDATE `bdys_process_spare_part_sync`
SET `cal_status` = CASE
        WHEN `material_group_code` IN ('04.02.16.54', '04.02.16.01', '04.02.16.02') THEN 2
        ELSE 3
    END,
    `modify_time` = NOW(),
    `modify_by` = 0
WHERE `cal_status` = 1
  AND `modify_time` >= NOW() - INTERVAL 1 DAY;
