-- +goose Up
-- 有価証券報告書の「主要な経営指標等の推移」（5期分）。当期のほか、前期以前の値も持つ（円。連結があれば連結、無ければ個別）。
-- 売上高・経常利益・当期純利益・総資産・純資産・営業CFなどが、日本基準・IFRS・米国基準を問わず入る。リーマン前後の長期の業績を、書類を読まずに取るために使う。
CREATE TABLE edinet_history (
    doc_id      text    NOT NULL REFERENCES edinet_documents (doc_id) ON DELETE CASCADE,
    element_id  text    NOT NULL,
    context     text    NOT NULL,
    value       numeric NOT NULL,
    PRIMARY KEY (doc_id, element_id, context)
);

-- 銘柄・決算期ごとの、5期分の経営指標。同じ決算期が複数の書類に入るときは、最も新しい提出（訂正を含む）の値を使う。
-- fy_endは、書類の決算期末から、コンテキスト（Prior1Year＝1年前）の分だけ遡った日付。element_idは、jpcrp_cor:〜SummaryOfBusinessResults。
CREATE VIEW business_results AS
SELECT DISTINCT ON (d.code, fy.fy_end, h.element_id)
    d.code, fy.fy_end, h.element_id, h.value, d.doc_id, d.accounting_std, d.scope, d.submit_date
FROM edinet_documents d
JOIN edinet_history h USING (doc_id)
CROSS JOIN LATERAL (
    SELECT (d.period_end - make_interval(years => COALESCE(substring(h.context FROM 'Prior(\d)Year')::int, 0)))::date AS fy_end
) fy
WHERE d.doc_type_code = '120' AND d.period_end IS NOT NULL
ORDER BY d.code, fy.fy_end, h.element_id, d.submit_date DESC, d.doc_id DESC;

-- +goose Down
DROP VIEW business_results;
DROP TABLE edinet_history;
