"""미국 히트맵용 us.json 만들기: S&P 500 종목, 업종, 발행주식수(백만 주).

실행: python3 tools/make_us.py   (지수 편입 종목이 바뀌었을 때 다시 실행)
출처
- 종목·업종: github.com/datasets/s-and-p-500-companies (위키백과 'List of S&P 500 companies', CC BY-SA 4.0)
- 주식수: github.com/rreichel3/US-Stock-Symbols 의 시가총액 / 종가, 없으면 SEC 연차보고서의 희석주식수
"""
import csv, datetime, io, json, pathlib, urllib.request

RAW = 'https://raw.githubusercontent.com/'
get = lambda path: urllib.request.urlopen(RAW + path, timeout=60).read().decode('utf-8')
table = lambda path: list(csv.DictReader(io.StringIO(get(path))))

SECTOR = {
    'Information Technology': '하드웨어', 'Communication Services': '커뮤니케이션', 'Consumer Discretionary': '경기소비재',
    'Consumer Staples': '필수소비재', 'Health Care': '헬스케어', 'Financials': '금융', 'Industrials': '산업재',
    'Energy': '에너지', 'Utilities': '유틸리티', 'Real Estate': '부동산', 'Materials': '소재',
}
SOFTWARE = {'Application Software', 'Systems Software', 'IT Consulting & Other Services', 'Internet Services & Infrastructure'}


def sector(row):
    sub = row['GICS Sub-Industry']
    if sub.startswith('Semiconductor'):
        return '반도체'
    return '소프트웨어' if sub in SOFTWARE else SECTOR[row['GICS Sector']]


def main():
    quotes = {}
    for ex in ('nasdaq', 'nyse', 'amex'):
        for q in json.loads(get(f'rreichel3/US-Stock-Symbols/main/{ex}/{ex}_full_tickers.json')):
            quotes[q['symbol'].strip().replace('/', '.')] = q
    filings = {r['Symbol']: r for r in table('datasets/s-and-p-500-companies-financials/main/data/constituents-financials.csv')}
    members = table('datasets/s-and-p-500-companies/main/data/constituents.csv')

    # 같은 회사의 주식이 두 종류(GOOGL·GOOG 등)면 회사 전체 주식수를 나눠 면적이 두 번 잡히지 않게 한다
    classes = {}
    for m in members:
        classes[m['CIK']] = classes.get(m['CIK'], 0) + 1

    sectors, rows, missing = [], [], []
    for m in members:
        sym, q = m['Symbol'], quotes.get(m['Symbol'], {})
        cap, price = float(q.get('marketCap') or 0), float((q.get('lastsale') or '0').strip('$').replace(',', ''))
        shares = cap / price if cap and price else float(filings.get(sym, {}).get('Diluted Shares') or 0)
        if not shares:
            missing.append(sym)
            continue
        name = sector(m)
        if name not in sectors:
            sectors.append(name)
        rows.append([sym, m['Security'], sectors.index(name), round(shares / classes[m['CIK']] / 1e6, 2)])
    out = {'made': datetime.date.today().isoformat(), 'source': 'Wikipedia "List of S&P 500 companies" (CC BY-SA 4.0), Nasdaq, SEC EDGAR',
           'sectors': sectors, 'rows': rows}
    path = pathlib.Path(__file__).resolve().parent.parent / 'us.json'
    path.write_text(json.dumps(out, ensure_ascii=False, separators=(',', ':')), encoding='utf-8')
    print(len(rows), '종목 저장, 주식수를 찾지 못한 종목:', missing or '없음')


if __name__ == '__main__':
    main()
