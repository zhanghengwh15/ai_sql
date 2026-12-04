
DROP TEMPORARY TABLE IF EXISTS `mwx_production_statistics_scope_tmp`;
DROP TEMPORARY TABLE IF EXISTS `mwx_production_statistics_closest_tmp`;
DROP TEMPORARY TABLE IF EXISTS `mwx_production_statistics_winner_tmp`;
DROP TEMPORARY TABLE IF EXISTS `mwx_production_statistics_baseline_tmp`;
DROP TEMPORARY TABLE IF EXISTS `mwx_production_statistics_update_tmp`;

-- 按 create_time 归入最近整点（半点归下一个），整点过 5 分钟再结算。
CREATE TEMPORARY TABLE `mwx_production_statistics_scope_tmp` (
    PRIMARY KEY (`id`)
) ENGINE=InnoDB AS
SELECT sample.`id`, sample.`factory_code`, sample.`workline_code`,
       sample.`hour_24num`, ABS(TIMESTAMPDIFF(SECOND, sample.`hour_24num`, sample.`create_time`)) AS `distance_seconds`
FROM (
    SELECT src.`id`, src.`factory_code`, src.`workline_code`, src.`create_time`,
           CAST(DATE_FORMAT(src.`create_time` + INTERVAL 30 MINUTE, '%Y-%m-%d %H:00:00') AS DATETIME) AS `hour_24num`
    FROM `mwx_production_statistics` AS src
    WHERE src.`cal_status` = 1
      AND src.`rec_status` = 1
      AND src.`create_time` < CAST(DATE_FORMAT(NOW() - INTERVAL 5 MINUTE, '%Y-%m-%d %H:00:00') AS DATETIME) + INTERVAL 30 MINUTE
) AS sample;

-- 同工厂、产线及整点取最小时间偏差；已结算的整点保留原样本。
CREATE TEMPORARY TABLE `mwx_production_statistics_closest_tmp` (
    KEY `idx_factory_line_hour` (`factory_code`, `workline_code`, `hour_24num`)
) ENGINE=InnoDB AS
SELECT candidate.`factory_code`, candidate.`workline_code`,
       candidate.`hour_24num`, MIN(candidate.`distance_seconds`) AS `distance_seconds`
FROM `mwx_production_statistics_scope_tmp` AS candidate
WHERE NOT EXISTS (
    SELECT 1
    FROM `mwx_production_statistics` AS finalized
    WHERE finalized.`factory_code` <=> candidate.`factory_code`
      AND finalized.`workline_code` = candidate.`workline_code`
      AND finalized.`hour_24num` = candidate.`hour_24num`
      AND (
          finalized.`cal_status` = 2
          OR finalized.`cal_status` >= 4
          OR (finalized.`cal_status` = 3 AND TIME(finalized.`hour_24num`) = '00:00:00')
      )
      AND finalized.`hour_24num` IS NOT NULL
      AND finalized.`rec_status` = 1
)
GROUP BY candidate.`factory_code`, candidate.`workline_code`, candidate.`hour_24num`;

-- 偏差相同时取最小 id，并查找恰好上一小时的历史有效样本。
CREATE TEMPORARY TABLE `mwx_production_statistics_winner_tmp` (
    PRIMARY KEY (`id`)
) ENGINE=InnoDB AS
SELECT winner.`id`, winner.`factory_code`, winner.`workline_code`,
       winner.`hour_24num`, current_sample.`total_output`, (
           SELECT CASE WHEN TIME(history.`hour_24num`) = '00:00:00' THEN 0.000 ELSE history.`total_output` END
           FROM `mwx_production_statistics` AS history
           WHERE history.`factory_code` <=> winner.`factory_code`
             AND history.`workline_code` = winner.`workline_code`
             AND history.`hour_24num` = winner.`hour_24num` - INTERVAL 1 HOUR
             AND (
                 history.`cal_status` = 2
                 OR history.`cal_status` >= 4
                 OR (history.`cal_status` = 3 AND TIME(history.`hour_24num`) = '00:00:00')
             )
             AND (
                 history.`total_output` > 0
                 OR TIME(history.`hour_24num`) = '00:00:00'
             )
             AND history.`rec_status` = 1
           ORDER BY history.`id`
           LIMIT 1
       ) AS `historical_output`
FROM (
    SELECT MIN(candidate.`id`) AS `id`, candidate.`factory_code`, candidate.`workline_code`, candidate.`hour_24num`
    FROM `mwx_production_statistics_scope_tmp` AS candidate
    INNER JOIN `mwx_production_statistics_closest_tmp` AS closest
        ON closest.`factory_code` <=> candidate.`factory_code`
       AND closest.`workline_code` = candidate.`workline_code`
       AND closest.`hour_24num` = candidate.`hour_24num`
       AND closest.`distance_seconds` = candidate.`distance_seconds`
    GROUP BY candidate.`factory_code`, candidate.`workline_code`, candidate.`hour_24num`
) AS winner
INNER JOIN `mwx_production_statistics` AS current_sample ON current_sample.`id` = winner.`id`;

-- 将同批入选样本单独暂存为下一小时的基准，避免在回写语句中重复引用同一临时表。
CREATE TEMPORARY TABLE `mwx_production_statistics_baseline_tmp` (
    KEY `idx_factory_line_next_hour` (`factory_code`, `workline_code`, `next_hour`)
) ENGINE=InnoDB AS
SELECT `factory_code`, `workline_code`,
       CASE WHEN TIME(`hour_24num`) = '00:00:00' THEN 0.000 ELSE `total_output` END AS `total_output`,
       `hour_24num` + INTERVAL 1 HOUR AS `next_hour`
FROM `mwx_production_statistics_winner_tmp`
WHERE `total_output` > 0
   OR TIME(`hour_24num`) = '00:00:00';

-- 物化本批回写结果，避免在 UPDATE 中重复执行多表关联和业务判断。
CREATE TEMPORARY TABLE `mwx_production_statistics_update_tmp` (
    PRIMARY KEY (`id`)
) ENGINE=InnoDB AS
SELECT candidate.`id`,
       CASE
           WHEN winner.`id` IS NULL THEN 3
           WHEN winner.`total_output` = 0 THEN 3
           WHEN TIME(winner.`hour_24num`) = '00:00:00' THEN 3
           ELSE 2
       END AS `new_cal_status`,
       winner.`hour_24num` AS `new_hour_24num`,
       CASE
           WHEN winner.`id` IS NULL THEN NULL
           WHEN TIME(winner.`hour_24num`) = '00:00:00' THEN 0.000
           WHEN winner.`total_output` = 0 THEN NULL
           ELSE GREATEST(winner.`total_output` - COALESCE(baseline.`total_output`, winner.`historical_output`), 0.000)
       END AS `new_time_output`
FROM `mwx_production_statistics_scope_tmp` AS candidate
LEFT JOIN `mwx_production_statistics_winner_tmp` AS winner ON winner.`id` = candidate.`id`
LEFT JOIN `mwx_production_statistics_baseline_tmp` AS baseline
    ON baseline.`factory_code` <=> winner.`factory_code`
   AND baseline.`workline_code` = winner.`workline_code`
   AND baseline.`next_hour` = winner.`hour_24num`;


-- 按企业及追溯产线编码补全博依特工厂单元名称。
UPDATE `mwx_production_statistics` AS statistics
INNER JOIN `mwx_production_statistics_scope_tmp` AS result
    ON result.`id` = statistics.`id`
INNER JOIN `mwx_factory_line` AS factory_line
    ON factory_line.`eid` = statistics.`eid`
   AND factory_line.`workline_code` = statistics.`workline_code`
SET statistics.`out_factory_name` = factory_line.`line_name`,
    statistics.`modify_time` = NOW(),
    statistics.`modify_by` = 0
WHERE statistics.`rec_status` = 1
  AND factory_line.`rec_status` = 1
  AND factory_line.`line_name` IS NOT NULL
  AND NOT (statistics.`out_factory_name` <=> factory_line.`line_name`);

-- 最后回写小时结算结果与 cal_status 状态，避免中间步骤未完成前提前改写状态。
UPDATE `mwx_production_statistics` AS src
INNER JOIN `mwx_production_statistics_update_tmp` AS result ON result.`id` = src.`id`
SET src.`cal_status` = result.`new_cal_status`,
    src.`hour_24num` = result.`new_hour_24num`,
    src.`time_output` = result.`new_time_output`,
    src.`modify_time` = NOW(),
    src.`modify_by` = 0
WHERE src.`cal_status` = 1
  AND src.`rec_status` = 1;


DROP TEMPORARY TABLE IF EXISTS `mwx_production_statistics_scope_tmp`;
DROP TEMPORARY TABLE IF EXISTS `mwx_production_statistics_closest_tmp`;
DROP TEMPORARY TABLE IF EXISTS `mwx_production_statistics_winner_tmp`;
DROP TEMPORARY TABLE IF EXISTS `mwx_production_statistics_baseline_tmp`;
DROP TEMPORARY TABLE IF EXISTS `mwx_production_statistics_update_tmp`;
