-- +goose Up
-- J-Quantsの調整後の値は、取得した時点までの分割しか反映しないので、分割のたびに、その銘柄の過去の行を計算し直す。
-- +goose StatementBegin
CREATE FUNCTION recompute_adjusted_prices(p_codes text[]) RETURNS bigint
LANGUAGE sql AS $$
    WITH factors AS (
        SELECT code, date,
            COALESCE(exp(sum(ln(COALESCE(NULLIF(adj_factor, 0), 1)))
                OVER (PARTITION BY code ORDER BY date DESC ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING)), 1) AS f
        FROM prices
        WHERE code = ANY(p_codes)
    ),
    updated AS (
        UPDATE prices p SET
            adj_open = round(p.open * c.f, 1), adj_high = round(p.high * c.f, 1), adj_low = round(p.low * c.f, 1),
            adj_close = round(p.close * c.f, 1), adj_volume = round(p.volume / c.f, 1), updated_at = now()
        FROM factors c
        WHERE p.code = c.code AND p.date = c.date AND p.close IS NOT NULL
          -- J-Quantsの値との丸めの違いだけの行は、書き換えない
          AND (p.adj_close IS NULL OR abs(p.adj_close - p.close * c.f) > greatest(0.11, p.close * c.f * 0.001))
        RETURNING 1
    )
    SELECT count(*) FROM updated
$$;
-- +goose StatementEnd

SELECT recompute_adjusted_prices(ARRAY(SELECT DISTINCT code FROM prices WHERE adj_factor <> 1));

-- +goose Down
DROP FUNCTION recompute_adjusted_prices(text[]);
