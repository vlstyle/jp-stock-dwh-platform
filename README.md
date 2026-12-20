# jp-stock-dwh-platform

日本株の株価・財務データを収集・保管し、スクリーニングするための基盤。

- 収集: [J-Quants API V2](https://jpx-jquants.com/ja/spec)から取得し、PostgreSQLへ冪等に保存する（再実行しても重複しない）
- 保管: PostgreSQL。スキーマは[migrations/](migrations/)（[goose](https://github.com/pressly/goose)）で管理する
- 分析: このリポジトリには含めない。スクリーニング条件・分析ロジックは、DBの読み取り専用ユーザーで接続する別リポジトリで実装する

取得したデータ自体はリポジトリに含めない。

## コマンド

```bash
export DATABASE_URL=postgres://user:pass@localhost:5432/stock
export JQUANTS_API_KEY=...

go run ./cmd/collector migrate
go run ./cmd/collector master
go run ./cmd/collector prices --from 2024-01-04 --to 2024-01-31
go run ./cmd/collector prices   # DBの最新日の翌日から今日(JST)まで
go run ./cmd/collector prices --lag-days 84   # 今日から84日前まで(Freeプランのデータ遅延)
go run ./cmd/collector financials --from 2024-08-23 --lag-days 84   # 開示日ごとに財務情報を取得
go run ./cmd/collector edinet --days 7                              # EDINETの有価証券報告書（直近7日）
```

| 環境変数 | 内容 |
|---|---|
| `DATABASE_URL` | PostgreSQL接続文字列（必須） |
| `JQUANTS_API_KEY` | J-Quants APIキー（`master`・`prices`で必須） |
| `EDINET_API_KEY` | EDINETのAPIキー（`edinet`で必須） |
| `EDINET_INTERVAL_MS` | EDINETへのリクエスト間隔(ミリ秒)。既定は1000 |
| `JQUANTS_RATE_PER_MIN` | 1分あたりのリクエスト数。既定は5（Freeプラン）。プランに合わせて上げる |

`prices`は平日を1日ずつ全銘柄分取得する。`financials`は平日を開示日ごとに全銘柄分取得し（`--from`省略時はDBの最新開示日から）、財務情報APIは他のAPIとは別枠の60リクエスト/分で動く。レート制限（429）を受けた場合は待機して再試行する。

`edinet`は、平日を1日ずつ、提出された有価証券報告書（上場会社のみ）の一覧を取得し、未保存の書類のXBRL(CSV形式)から、当期末の貸借対照表の現金・有価証券・借入金・社債などを保存する。`--from`省略時は`--to`（既定は今日）の`--days`日前（既定7）から。連結があれば連結、無ければ個別を使い、日本基準(`jppfs_cor`)とIFRS(`jpigp_cor`)の要素を保存する。EDINETはエラーをHTTP 200の本文で返すので、本文も確認している。

## テーブル

| テーブル | 内容 | 主キー |
|---|---|---|
| `listed_info` | 上場銘柄一覧（`/equities/master`） | `(code, date)` |
| `prices` | 株価四本値（`/equities/bars/daily`）。分割・併合があった銘柄は、過去の行の調整後の値（`adj_*`）を計算し直す | `(code, date)` |
| `edinet_documents` | EDINETの有価証券報告書のメタデータ（銘柄コード、決算期末、会計基準、連結/個別） | `doc_id` |
| `edinet_facts` | 上記の書類の、当期末の現金・有価証券・有利子負債と、当期の損益計算書・CF・貸借対照表の主要科目（日本基準。IFRSは損益・CFの売上・売上総利益・営業利益・減価償却費・営業CFなど、`jpigp_cor:〜IFRS`の語頭で選んだ科目のみ。経常利益・当期利益・営業CF・投資CF・設備投資・配当支払・自己株式の取得、流動資産・売掛金・棚卸資産・有形固定資産・買掛金・負債・純資産など）に関する項目（円） | `(doc_id, element_id)` |
| `edinet_history` | 上記の書類の「主要な経営指標等の推移」（5期分）。売上高・経常利益・当期純利益・総資産・純資産・営業CFなど（`jpcrp_cor:〜SummaryOfBusinessResults`）を、当期と前期以前（`Prior1Year`〜`Prior4Year`）のコンテキストごとに保存する。日本基準・IFRS・米国基準を問わない | `(doc_id, element_id, context)` |
| `financials` | 財務情報（`/fins/summary`）。主要な項目は列に、全項目は`raw`(jsonb)に保存。訂正開示も別レコード | `(code, disc_no)` |

## ビュー

`valuation`: 銘柄ごとの最新の株価日を基準にした割安度指標（`pbr`、`per`、`f_per`(予想PER)、`f_dividend_yield`、`eq_ar`、`roe`、`cfo`、`cash_eq`(現金及び現金同等物)、`market_cap`(時価総額)、`cash_to_mcap`(現金/時価総額)、`net_cash`(ネットキャッシュ)、`net_cash_to_mcap`(ネットキャッシュ/時価総額)など）。分析側はこのビューを入口にする。

- 対象は、全体の最新株価日から7日以内に株価がある銘柄（上場廃止などで古い株価しかない銘柄は含めない）
- 財務は、株価日以前に開示された最新のものを使う（`bps`・`f_eps`などは項目ごとに最新の値がある開示を選ぶ）
- `roe`・`cfo`・`fy_disc_date`は、直近の通期の決算短信から取る（予想修正は使わない）
- `per`は直近の通期(`FY`)の実績EPS、`f_per`は最新の開示の通期予想EPSで計算する
- EPS・BPS・配当は、開示後の株式分割・併合を`split_factor()`（株価の調整係数の累積）で現在の株数に換算する
- 分割の前後の開示は、株数・EPS・BPSがどちらの基準かが、開示日だけでは決まらない。`split_basis_factor()`が、開示の株数（EPS・BPSは純利益÷EPS）を分割より前の開示の株数と比べて判定する（`annual_results`・`valuation_history`も同じ）。1.5倍未満の比率や、比べる開示が無い場合は、判定しない。配当は対象外
- 値が0以下のEPS・BPSの銘柄は、`per`・`pbr`をNULLにする
- 連結決算の項目を使う（非連結のみ提出の企業は、J-Quantsが個別の値を入れる）

`net_cash`は、銘柄ごとの最新の有価証券報告書（`edinet_balance`ビュー）から、現金（現金及び預金。無ければ現金同等物）＋有価証券＋投資有価証券×70%−有利子負債（短期・長期借入金、社債、CP、新株予約権付社債。IFRSは社債及び借入金）で算出する。リース債務は含めない。銀行・証券の科目を持つ会社と、業種が銀行・証券・保険・その他金融の会社は、`net_cash`がNULL。`net_cash_ex_inv`は投資有価証券を含めない値。決算期末から有報提出までの、最大約1年の遅れがあり、`balance_period_end`で確認できる。

## テスト

`TEST_DATABASE_URL`を設定すると、PostgreSQLを使う統合テストも実行する（未設定ならスキップ）。

```bash
TEST_DATABASE_URL=postgres://user:pass@localhost:5432/stock_test go test ./...
```

## イメージ

`main`へのpushで、`ghcr.io/vlstyle/jp-stock-dwh-platform`に`<commit sha>`と`latest`のタグでpushする。

`business_results`: 銘柄・決算期ごとの5期分の経営指標（`edinet_history`の値）。`fy_end`は、書類の決算期末から、コンテキスト（`Prior1Year`＝1年前）の分だけ遡った日付。同じ決算期が複数の書類に入るときは、最も新しい提出（訂正を含む）の値を使う。営業利益は、経営指標等の表に無い。EDINETで取れる有価証券報告書（約10年分）まで遡れ、リーマン期の前後は、取り込み済みの書類の範囲に限られる。
- 既存の書類は、`edinet_history`と、IFRSの損益の科目を取り込む前に保存したもので、値が無い。`collector edinet --refetch --from … --to …`で、提出日を指定して取得し直す（`--codes`で銘柄を絞れる）

`cost_structure`: 銘柄ごとの最新の有価証券報告書（日本基準のみ）から、固定費・変動費を近似したビュー。変動費＝売上原価−売上原価に含まれる減価償却費、固定費＝販管費＋売上原価に含まれる減価償却費（減価償却費はCF計算書の値から、販管費注記の分を引く）。`variable_cost_ratio`・`fixed_cost_ratio`（対売上高）、`bep_sales`（損益分岐点売上高）、`bep_ratio`（損益分岐点売上高÷売上高。低いほど、売上が減っても赤字になりにくい）を持つ。必要な科目（売上高・売上原価・販管費・減価償却費）のどれかが無い会社は含まれない。IFRS・米国基準は対象外。
- 変動費は、売上原価の人件費・外注費・賃借料などの固定的な費用を含むため、過大になる。固定費・損益分岐点は、過小になる方向の近似
- 既存の書類は、取り込む科目を増やす前に保存したもので、科目が無い。`collector edinet --refetch --codes <コード> --from … --to …`で、提出日を指定して取得し直す

`annual_results`: 銘柄・決算期ごとの通期(`FY`)の決算の推移。値は決算短信（`doc_type`が`FinancialStatements`の開示。訂正があれば最新）から取り、業績・配当の予想修正は使わない。決算短信がまだ無い決算期は含まれない。売上・営業利益・純利益・EPS（株式分割を調整）・総資産・CFなどと、`op_margin`・`np_margin`・`roa`・`fcf`、前年比（`sales_yoy`・`op_yoy`・`np_yoy`・`eps_yoy`）、3年の売上CAGR（`sales_cagr_3y`）を持つ。前年比は、直前の決算期が約1年前で、分母が正の場合だけ計算する。

`sector_stats`: 東証33業種（と全体＝`'全体'`）ごとの、指標（`per`・`pbr`・`roe`・`op_margin`・`roa`・`sales_yoy`など）の分布の、**最新のスナップショット**。1行が「業種×指標」で、`n`（件数）・`p25`・`median`・`p75`・`snapshot_date`を持つ。対象は、`valuation`に含まれる銘柄で、値がNULLの銘柄は`n`に含まれない。
- スナップショットは、`collector snapshot`が、`sector_stats_live`（現在の`valuation`から計算するビュー。十数秒かかる）の結果を、最新の株価日の日付で`sector_stats_daily`に保存する。同じ日付での再実行は、置き換える。業種ごとの推移は、`sector_stats_daily`に貯まる（過去分は、さかのぼって作れない）
- 通常は、`sector_stats`を読む。`valuation`の更新後に`snapshot`を実行しないと、古い分布のまま

`screening_live`・`screening_daily`・`screening`: スクリーニング用に、`valuation`・`annual_results`・`cost_structure`を、銘柄ごとの1行（`per`・`pbr`・`f_per`・`psr`・`roe`・`roa`・`op_margin`・`sales_cagr_3y`・`bep_ratio`・`fy_age_days`など）にまとめたもの。`screening_live`は、現在の値を計算するビュー（約1分かかる）。`screening_daily`は、`collector snapshot`が、最新の株価日の日付で保存する日次のスナップショット（同じ日付での再実行は置き換える）。`screening`は、最新のスナップショット。スクリーニングの結果と、前日との差分は、日ごとのスナップショットに条件を当てて、再現できる。
- `screening_live`は、`valuation`をMATERIALIZEDで先に確定させている（結合の形によって、実行計画が悪くなり、数分以上かかることがあるため）

- `split_factor()`は、`prices`のうち、調整（`adj_factor <> 1`。約530万行のうち約1,000行）がある行だけの部分インデックス`prices_adj_events_idx`を使う。使わないと、`valuation`の全銘柄の計算が、数分〜十数分かかる（1銘柄につき、約11回呼ぶため）

`financial_statements`: 有価証券報告書（日本基準）の、貸借対照表・損益計算書・キャッシュフロー計算書の主要科目を、銘柄・決算期ごとに1行にしたもの（円）。分析レポートの要約財務諸表と、経年の推移に使う。現金、売掛金、棚卸資産、流動資産、有形・無形固定資産、資産合計、買掛金、短期・長期借入金、流動・固定負債、負債合計、純資産、売上、原価率・販管費率、営業・経常利益、純利益、営業・投資・財務CF、設備投資、減価償却費、配当の支払、自己株式の取得と、`fcf`（営業CF−設備投資）、`current_ratio`、`equity_ratio`、`roic`（営業利益×0.7÷(純資産＋有利子負債)）、`accrual_ratio`（(純利益−営業CF)÷総資産）、`ebitda`、`net_cash`、`payout_ratio`・`total_return_ratio`（配当・自社株買い÷純利益）。科目の名前の違い（受取手形及び売掛金と契約資産、棚卸資産の内訳など）は、ビュー側で吸収する。開示のない科目は、NULL。IFRSの会社は、含まれない。
- `edinet_facts`に、科目が入るのは、取り込み項目の拡張（`collector edinet`）後に、取得し直した書類だけ。それ以前の書類は、貸借対照表の詳細などが、NULLになる

`valuation_history`: 各決算期末の株価（決算期末以前の最後の取引日の終値）と、その決算期の決算から計算した、株価指標（`per`・`pbr`・`psr`・`pcfr`・`ev_ebitda`・時価総額）の推移。決算の値の選び方は、`annual_results`と同じ。時価総額は、当時の株価×株価日の時点にそろえた発行済株式数（自己株式を除く）。株価は、J-Quantsの保持期間（約5年）の範囲。
