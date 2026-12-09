-- +goose Up
-- 開示の株数・EPS・BPSが、分割の前と後のどちらの基準かは、開示日だけでは決まらない（分割後の開示や訂正が分割前の基準のことも、
-- 分割前の開示が分割後の基準のこともある）。分割の前後の開示は、その開示の株数を、分割より前の開示の株数と比べて判定する。
-- 判定できない場合はNULLを返し、呼び出し側は、これまでの計算を使う。
--   p_observed: 開示の発行済株式数。EPS・BPSの場合は、純利益÷EPS
--   p_outstanding: 比べる相手を、自己株式を除いた株数にする（EPS・BPSの場合）
-- 戻り値は、開示の基準に未反映の分割の、調整係数の積（split_factorと同じ向き）。
-- +goose StatementBegin
CREATE FUNCTION split_basis_factor(p_code text, p_period_end date, p_disc date, p_observed numeric, p_outstanding boolean) RETURNS numeric
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_from    date := LEAST(COALESCE(p_period_end, p_disc), p_disc) - 10;
    v_to      date := p_disc + 120;
    v_dates   date[];
    v_factors numeric[];
    v_anchor_date date;
    v_anchor  numeric;
    v_cum     numeric := 1;
    v_error   float8;
    v_best    float8;
    v_reflected int := 0;
BEGIN
    SELECT array_agg(date ORDER BY date), array_agg(adj_factor ORDER BY date) INTO v_dates, v_factors
    FROM prices
    WHERE code = p_code AND adj_factor <> 1 AND adj_factor > 0 AND date > v_from AND date <= v_to;

    -- 1.5倍以上の、0.5刻みの比率の分割・併合だけを判定する。ほかは、増資などと区別できない
    IF v_dates IS NULL OR p_observed IS NULL OR p_observed <= 0
       OR EXISTS (SELECT 1 FROM unnest(v_factors) AS x
                  WHERE greatest(x, 1 / x) < 1.49 OR abs(greatest(x, 1 / x) * 2 - round(greatest(x, 1 / x) * 2)) > 0.001) THEN
        RETURN NULL;
    END IF;

    -- 分割の公表より前とみなせる開示を、基準にする
    SELECT disc_date, sh_out_fy - CASE WHEN p_outstanding THEN COALESCE(tr_sh_fy, 0) ELSE 0 END
    INTO v_anchor_date, v_anchor
    FROM financials
    WHERE code = p_code AND disc_date < v_dates[1] - 120 AND sh_out_fy > 0
    ORDER BY disc_date DESC, cur_per_en DESC NULLS LAST, disc_time DESC NULLS LAST, disc_no DESC LIMIT 1;

    IF v_anchor IS NULL OR v_anchor <= 0 THEN
        RETURN NULL;
    END IF;
    v_anchor := v_anchor / (split_factor(p_code, v_anchor_date) / split_factor(p_code, v_dates[1] - 1));

    FOR i IN 0 .. array_length(v_factors, 1) LOOP
        IF i > 0 THEN
            v_cum := v_cum * v_factors[i];
        END IF;
        v_error := abs(ln((p_observed * v_cum / v_anchor)::float8));
        IF v_best IS NULL OR v_error < v_best THEN
            v_best := v_error;
            v_reflected := i;
        END IF;
    END LOOP;

    IF v_best > 0.15 THEN
        RETURN NULL;
    END IF;

    v_cum := split_factor(p_code, v_to);
    FOR i IN v_reflected + 1 .. array_length(v_factors, 1) LOOP
        v_cum := v_cum * v_factors[i];
    END LOOP;
    RETURN v_cum;
END
$$;
-- +goose StatementEnd

CREATE OR REPLACE VIEW annual_results AS
WITH fy AS (
    SELECT DISTINCT ON (code, cur_fy_en)
        code, cur_fy_en AS fy_end, disc_date,
        sales, op, odp, np, eps * COALESCE(split_basis_factor(code, cur_per_en, disc_date, np / NULLIF(eps, 0), true), split_factor(code, disc_date)) AS eps, ta, eq, eq_ar,
        bps * COALESCE(split_basis_factor(code, cur_per_en, disc_date, np / NULLIF(eps, 0), true), split_factor(code, disc_date)) AS bps, cfo, cfi, cff, cash_eq, roe, div_ann
    FROM financials
    WHERE cur_per_type = 'FY' AND cur_fy_en IS NOT NULL AND doc_type LIKE '%FinancialStatements%'
    ORDER BY code, cur_fy_en, disc_date DESC, disc_time DESC NULLS LAST, disc_no DESC
),
lagged AS (
    SELECT fy.*,
        lag(fy_end) OVER w AS prev_fy_end, lag(sales) OVER w AS prev_sales, lag(op) OVER w AS prev_op,
        lag(np) OVER w AS prev_np, lag(eps) OVER w AS prev_eps,
        lag(fy_end, 3) OVER w AS prev3_fy_end, lag(sales, 3) OVER w AS prev3_sales
    FROM fy
    WINDOW w AS (PARTITION BY code ORDER BY fy_end)
)
SELECT
    code, fy_end, disc_date,
    sales, op, odp, np, eps, ta, eq, eq_ar, bps, cfo, cfi, cff, cash_eq, roe, div_ann,
    op / NULLIF(sales, 0)                  AS op_margin,
    np / NULLIF(sales, 0)                  AS np_margin,
    np / NULLIF(ta, 0)                     AS roa,
    cfo + cfi                              AS fcf,
    CASE WHEN fy_end - prev_fy_end BETWEEN 350 AND 380 AND prev_sales > 0 THEN sales / prev_sales - 1 END AS sales_yoy,
    CASE WHEN fy_end - prev_fy_end BETWEEN 350 AND 380 AND prev_op > 0 THEN op / prev_op - 1 END          AS op_yoy,
    CASE WHEN fy_end - prev_fy_end BETWEEN 350 AND 380 AND prev_np > 0 THEN np / prev_np - 1 END          AS np_yoy,
    CASE WHEN fy_end - prev_fy_end BETWEEN 350 AND 380 AND prev_eps > 0 THEN eps / prev_eps - 1 END       AS eps_yoy,
    CASE WHEN fy_end - prev3_fy_end BETWEEN 1050 AND 1130 AND prev3_sales > 0 AND sales > 0
         THEN power(sales / prev3_sales, 1.0 / 3) - 1 END                                                  AS sales_cagr_3y
FROM lagged;

CREATE OR REPLACE VIEW valuation AS
WITH latest_price AS (
    SELECT DISTINCT ON (code) code, date, close
    FROM prices
    WHERE close IS NOT NULL
      AND date >= (SELECT max(date) FROM prices) - 7
    ORDER BY code, date DESC
),
latest_info AS (
    SELECT DISTINCT ON (code) code, co_name, mkt_nm, s33_nm
    FROM listed_info
    ORDER BY code, date DESC
)
SELECT
    p.code,
    i.co_name,
    i.mkt_nm,
    i.s33_nm,
    p.date                                              AS price_date,
    p.close,
    b.disc_date                                         AS bps_disc_date,
    b.bps * b.factor           AS bps,
    CASE WHEN b.bps > 0 THEN p.close / (b.bps * b.factor) END
                                                        AS pbr,
    a.disc_date                                         AS eps_disc_date,
    a.eps * a.factor           AS eps,
    CASE WHEN a.eps > 0 THEN p.close / (a.eps * a.factor) END
                                                        AS per,
    f.disc_date                                         AS f_eps_disc_date,
    f.f_eps * f.factor         AS f_eps,
    CASE WHEN f.f_eps > 0 THEN p.close / (f.f_eps * f.factor) END
                                                        AS f_per,
    d.f_div_ann * split_factor(p.code, d.disc_date)     AS f_div_ann,
    CASE WHEN d.f_div_ann > 0 THEN d.f_div_ann * split_factor(p.code, d.disc_date) / p.close END
                                                        AS f_dividend_yield,
    e.disc_date                                         AS eq_ar_disc_date,
    e.eq_ar,
    r.roe,
    r.cfo,
    r.disc_date                                         AS fy_disc_date,
    c.disc_date                                         AS cash_disc_date,
    c.cash_eq,
    p.close * sh.shares / sh.factor
                                                        AS market_cap,
    CASE WHEN sh.shares > 0 THEN c.cash_eq / (p.close * sh.shares / sh.factor) END
                                                        AS cash_to_mcap,
    eb.period_end                                       AS balance_period_end,
    eb.cash                                             AS bs_cash,
    eb.interest_bearing_debt,
    CASE WHEN NOT COALESCE(i.s33_nm ~ '銀行|証券|保険|金融', false) THEN eb.net_cash END                  AS net_cash,
    CASE WHEN NOT COALESCE(i.s33_nm ~ '銀行|証券|保険|金融', false) THEN eb.net_cash_ex_inv END          AS net_cash_ex_inv,
    CASE WHEN sh.shares > 0 AND NOT COALESCE(i.s33_nm ~ '銀行|証券|保険|金融', false) THEN eb.net_cash / (p.close * sh.shares / sh.factor) END
                                                        AS net_cash_to_mcap
FROM latest_price p
LEFT JOIN latest_info i USING (code)
LEFT JOIN LATERAL (
    SELECT disc_date, bps, COALESCE(split_basis_factor(code, cur_per_en, disc_date, np / NULLIF(eps, 0), true), split_factor(code, disc_date)) AS factor FROM financials
    WHERE code = p.code AND disc_date <= p.date AND bps IS NOT NULL
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) b ON true
LEFT JOIN LATERAL (
    SELECT disc_date, eps, COALESCE(split_basis_factor(code, cur_per_en, disc_date, np / NULLIF(eps, 0), true), split_factor(code, disc_date)) AS factor FROM financials
    WHERE code = p.code AND disc_date <= p.date AND cur_per_type = 'FY' AND eps IS NOT NULL
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) a ON true
LEFT JOIN LATERAL (
    SELECT disc_date, f_eps, COALESCE(split_basis_factor(code, cur_per_en, disc_date, f_np / NULLIF(f_eps, 0), true), split_factor(code, disc_date)) AS factor FROM financials
    WHERE code = p.code AND disc_date <= p.date AND f_eps IS NOT NULL
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) f ON true
LEFT JOIN LATERAL (
    SELECT disc_date, f_div_ann FROM financials
    WHERE code = p.code AND disc_date <= p.date AND f_div_ann IS NOT NULL
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) d ON true
LEFT JOIN LATERAL (
    SELECT disc_date, eq_ar FROM financials
    WHERE code = p.code AND disc_date <= p.date AND eq_ar IS NOT NULL
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) e ON true
LEFT JOIN LATERAL (
    SELECT disc_date, roe, cfo FROM financials
    WHERE code = p.code AND disc_date <= p.date AND cur_per_type = 'FY' AND doc_type LIKE '%FinancialStatements%'
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) r ON true
LEFT JOIN LATERAL (
    SELECT disc_date, cash_eq FROM financials
    WHERE code = p.code AND disc_date <= p.date AND cash_eq IS NOT NULL
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) c ON true
LEFT JOIN LATERAL (
    SELECT disc_date, sh_out_fy - COALESCE(tr_sh_fy, 0) AS shares,
        COALESCE(split_basis_factor(code, cur_per_en, disc_date, sh_out_fy, false), split_factor(code, disc_date)) AS factor
    FROM financials
    WHERE code = p.code AND disc_date <= p.date AND sh_out_fy IS NOT NULL
    ORDER BY disc_date DESC, cur_per_en DESC NULLS LAST, disc_time DESC, disc_no DESC LIMIT 1
) sh ON true
LEFT JOIN edinet_balance eb ON eb.code = p.code;

CREATE OR REPLACE VIEW valuation_history AS
WITH fy AS (
    SELECT DISTINCT ON (code, cur_fy_en)
        code, cur_fy_en AS fy_end, sales, np, eq, sh_out_fy - COALESCE(tr_sh_fy, 0) AS shares,
        sh_out_fy, cur_per_en, disc_date
    FROM financials
    WHERE cur_per_type = 'FY' AND cur_fy_en IS NOT NULL AND doc_type LIKE '%FinancialStatements%'
    ORDER BY code, cur_fy_en, disc_date DESC, disc_time DESC NULLS LAST, disc_no DESC
),
priced AS (
    SELECT fy.code, fy.fy_end, fy.sales, fy.np, fy.eq, p.close AS price, p.date AS price_date,
        -- 株価日の時点の株数にそろえる
        COALESCE(round(fy.shares / split_basis_factor(fy.code, fy.cur_per_en, fy.disc_date, fy.sh_out_fy, false) * split_factor(fy.code, p.date)),
                 fy.shares) AS shares
    FROM fy
    LEFT JOIN LATERAL (
        SELECT close, date FROM prices
        WHERE code = fy.code AND date <= fy.fy_end AND date > fy.fy_end - 10 AND close IS NOT NULL
        ORDER BY date DESC LIMIT 1
    ) p ON true
)
SELECT
    pr.code, pr.fy_end, pr.price_date, pr.price, pr.shares,
    pr.price * pr.shares                                                                  AS market_cap,
    CASE WHEN pr.np > 0 THEN pr.price * pr.shares / pr.np END                             AS per,
    CASE WHEN pr.eq > 0 THEN pr.price * pr.shares / pr.eq END                             AS pbr,
    CASE WHEN pr.sales > 0 THEN pr.price * pr.shares / pr.sales END                       AS psr,
    CASE WHEN s.cfo > 0 THEN pr.price * pr.shares / s.cfo END                             AS pcfr,
    pr.price * pr.shares - s.net_cash                                                     AS ev,
    CASE WHEN s.ebitda > 0 THEN (pr.price * pr.shares - s.net_cash) / s.ebitda END        AS ev_ebitda
FROM priced pr
LEFT JOIN financial_statements s ON s.code = pr.code AND s.fy_end = pr.fy_end;

-- +goose Down
CREATE OR REPLACE VIEW annual_results AS
WITH fy AS (
    SELECT DISTINCT ON (code, cur_fy_en)
        code, cur_fy_en AS fy_end, disc_date,
        sales, op, odp, np, eps * split_factor(code, disc_date) AS eps, ta, eq, eq_ar,
        bps * split_factor(code, disc_date) AS bps, cfo, cfi, cff, cash_eq, roe, div_ann
    FROM financials
    WHERE cur_per_type = 'FY' AND cur_fy_en IS NOT NULL AND doc_type LIKE '%FinancialStatements%'
    ORDER BY code, cur_fy_en, disc_date DESC, disc_time DESC NULLS LAST, disc_no DESC
),
lagged AS (
    SELECT fy.*,
        lag(fy_end) OVER w AS prev_fy_end, lag(sales) OVER w AS prev_sales, lag(op) OVER w AS prev_op,
        lag(np) OVER w AS prev_np, lag(eps) OVER w AS prev_eps,
        lag(fy_end, 3) OVER w AS prev3_fy_end, lag(sales, 3) OVER w AS prev3_sales
    FROM fy
    WINDOW w AS (PARTITION BY code ORDER BY fy_end)
)
SELECT
    code, fy_end, disc_date,
    sales, op, odp, np, eps, ta, eq, eq_ar, bps, cfo, cfi, cff, cash_eq, roe, div_ann,
    op / NULLIF(sales, 0)                  AS op_margin,
    np / NULLIF(sales, 0)                  AS np_margin,
    np / NULLIF(ta, 0)                     AS roa,
    cfo + cfi                              AS fcf,
    CASE WHEN fy_end - prev_fy_end BETWEEN 350 AND 380 AND prev_sales > 0 THEN sales / prev_sales - 1 END AS sales_yoy,
    CASE WHEN fy_end - prev_fy_end BETWEEN 350 AND 380 AND prev_op > 0 THEN op / prev_op - 1 END          AS op_yoy,
    CASE WHEN fy_end - prev_fy_end BETWEEN 350 AND 380 AND prev_np > 0 THEN np / prev_np - 1 END          AS np_yoy,
    CASE WHEN fy_end - prev_fy_end BETWEEN 350 AND 380 AND prev_eps > 0 THEN eps / prev_eps - 1 END       AS eps_yoy,
    CASE WHEN fy_end - prev3_fy_end BETWEEN 1050 AND 1130 AND prev3_sales > 0 AND sales > 0
         THEN power(sales / prev3_sales, 1.0 / 3) - 1 END                                                  AS sales_cagr_3y
FROM lagged;

CREATE OR REPLACE VIEW valuation AS
WITH latest_price AS (
    SELECT DISTINCT ON (code) code, date, close
    FROM prices
    WHERE close IS NOT NULL
      AND date >= (SELECT max(date) FROM prices) - 7
    ORDER BY code, date DESC
),
latest_info AS (
    SELECT DISTINCT ON (code) code, co_name, mkt_nm, s33_nm
    FROM listed_info
    ORDER BY code, date DESC
)
SELECT
    p.code,
    i.co_name,
    i.mkt_nm,
    i.s33_nm,
    p.date                                              AS price_date,
    p.close,
    b.disc_date                                         AS bps_disc_date,
    b.bps * split_factor(p.code, b.disc_date)           AS bps,
    CASE WHEN b.bps > 0 THEN p.close / (b.bps * split_factor(p.code, b.disc_date)) END
                                                        AS pbr,
    a.disc_date                                         AS eps_disc_date,
    a.eps * split_factor(p.code, a.disc_date)           AS eps,
    CASE WHEN a.eps > 0 THEN p.close / (a.eps * split_factor(p.code, a.disc_date)) END
                                                        AS per,
    f.disc_date                                         AS f_eps_disc_date,
    f.f_eps * split_factor(p.code, f.disc_date)         AS f_eps,
    CASE WHEN f.f_eps > 0 THEN p.close / (f.f_eps * split_factor(p.code, f.disc_date)) END
                                                        AS f_per,
    d.f_div_ann * split_factor(p.code, d.disc_date)     AS f_div_ann,
    CASE WHEN d.f_div_ann > 0 THEN d.f_div_ann * split_factor(p.code, d.disc_date) / p.close END
                                                        AS f_dividend_yield,
    e.disc_date                                         AS eq_ar_disc_date,
    e.eq_ar,
    r.roe,
    r.cfo,
    r.disc_date                                         AS fy_disc_date,
    c.disc_date                                         AS cash_disc_date,
    c.cash_eq,
    p.close * sh.shares / split_factor(p.code, sh.disc_date)
                                                        AS market_cap,
    CASE WHEN sh.shares > 0 THEN c.cash_eq / (p.close * sh.shares / split_factor(p.code, sh.disc_date)) END
                                                        AS cash_to_mcap,
    eb.period_end                                       AS balance_period_end,
    eb.cash                                             AS bs_cash,
    eb.interest_bearing_debt,
    CASE WHEN NOT COALESCE(i.s33_nm ~ '銀行|証券|保険|金融', false) THEN eb.net_cash END                  AS net_cash,
    CASE WHEN NOT COALESCE(i.s33_nm ~ '銀行|証券|保険|金融', false) THEN eb.net_cash_ex_inv END          AS net_cash_ex_inv,
    CASE WHEN sh.shares > 0 AND NOT COALESCE(i.s33_nm ~ '銀行|証券|保険|金融', false) THEN eb.net_cash / (p.close * sh.shares / split_factor(p.code, sh.disc_date)) END
                                                        AS net_cash_to_mcap
FROM latest_price p
LEFT JOIN latest_info i USING (code)
LEFT JOIN LATERAL (
    SELECT disc_date, bps FROM financials
    WHERE code = p.code AND disc_date <= p.date AND bps IS NOT NULL
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) b ON true
LEFT JOIN LATERAL (
    SELECT disc_date, eps FROM financials
    WHERE code = p.code AND disc_date <= p.date AND cur_per_type = 'FY' AND eps IS NOT NULL
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) a ON true
LEFT JOIN LATERAL (
    SELECT disc_date, f_eps FROM financials
    WHERE code = p.code AND disc_date <= p.date AND f_eps IS NOT NULL
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) f ON true
LEFT JOIN LATERAL (
    SELECT disc_date, f_div_ann FROM financials
    WHERE code = p.code AND disc_date <= p.date AND f_div_ann IS NOT NULL
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) d ON true
LEFT JOIN LATERAL (
    SELECT disc_date, eq_ar FROM financials
    WHERE code = p.code AND disc_date <= p.date AND eq_ar IS NOT NULL
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) e ON true
LEFT JOIN LATERAL (
    SELECT disc_date, roe, cfo FROM financials
    WHERE code = p.code AND disc_date <= p.date AND cur_per_type = 'FY' AND doc_type LIKE '%FinancialStatements%'
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) r ON true
LEFT JOIN LATERAL (
    SELECT disc_date, cash_eq FROM financials
    WHERE code = p.code AND disc_date <= p.date AND cash_eq IS NOT NULL
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) c ON true
LEFT JOIN LATERAL (
    SELECT disc_date, sh_out_fy - COALESCE(tr_sh_fy, 0) AS shares FROM financials
    WHERE code = p.code AND disc_date <= p.date AND sh_out_fy IS NOT NULL
    ORDER BY disc_date DESC, disc_time DESC, disc_no DESC LIMIT 1
) sh ON true
LEFT JOIN edinet_balance eb ON eb.code = p.code;

CREATE OR REPLACE VIEW valuation_history AS
WITH fy AS (
    SELECT DISTINCT ON (code, cur_fy_en)
        code, cur_fy_en AS fy_end, sales, np, eq, sh_out_fy - COALESCE(tr_sh_fy, 0) AS shares
    FROM financials
    WHERE cur_per_type = 'FY' AND cur_fy_en IS NOT NULL AND doc_type LIKE '%FinancialStatements%'
    ORDER BY code, cur_fy_en, disc_date DESC, disc_time DESC NULLS LAST, disc_no DESC
),
priced AS (
    SELECT fy.*, p.close AS price, p.date AS price_date
    FROM fy
    LEFT JOIN LATERAL (
        SELECT close, date FROM prices
        WHERE code = fy.code AND date <= fy.fy_end AND date > fy.fy_end - 10 AND close IS NOT NULL
        ORDER BY date DESC LIMIT 1
    ) p ON true
)
SELECT
    pr.code, pr.fy_end, pr.price_date, pr.price, pr.shares,
    pr.price * pr.shares                                                                  AS market_cap,
    CASE WHEN pr.np > 0 THEN pr.price * pr.shares / pr.np END                             AS per,
    CASE WHEN pr.eq > 0 THEN pr.price * pr.shares / pr.eq END                             AS pbr,
    CASE WHEN pr.sales > 0 THEN pr.price * pr.shares / pr.sales END                       AS psr,
    CASE WHEN s.cfo > 0 THEN pr.price * pr.shares / s.cfo END                             AS pcfr,
    pr.price * pr.shares - s.net_cash                                                     AS ev,
    CASE WHEN s.ebitda > 0 THEN (pr.price * pr.shares - s.net_cash) / s.ebitda END        AS ev_ebitda
FROM priced pr
LEFT JOIN financial_statements s ON s.code = pr.code AND s.fy_end = pr.fy_end;

DROP FUNCTION split_basis_factor(text, date, date, numeric, boolean);
