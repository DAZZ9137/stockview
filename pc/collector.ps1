# DAZZ 시세판 수집기 (Windows PowerShell 5.1 이상, 추가 설치 없음)
# 장중에 키움 REST API로 코스피·코스닥 시총 상위 종목 시세를 받아 본인만 볼 수 있는 저장소에 올린다.
# 시세 조회만 한다. 주문·계좌 조회 기능은 없다.
#   처음 실행: 앱키·시크릿키·연결 코드를 묻는다.   다시 입력: setup.bat
param([switch]$Setup, [switch]$Once, [switch]$IpOnly, [int]$Every = 30, [int]$Top = 200,
      [string]$KiwoomUrl = 'https://api.kiwoom.com',
      [string]$TokenUrl = 'https://securetoken.googleapis.com',
      [string]$StoreUrl = 'https://firestore.googleapis.com',
      [string]$IpUrl = 'https://api.ipify.org',
      [string]$ConfigDir = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'stockview'))
$ErrorActionPreference = 'Stop'
$Version = 4
# PowerShell 5.1에서 배열이 {value,Count}로 저장되는 문제 방지
Remove-TypeData -TypeName System.Array -ErrorAction SilentlyContinue
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
[Net.ServicePointManager]::Expect100Continue = $false
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

# 매매일지와 같은 Firebase 프로젝트. 이 값은 공개용 식별자이며 접근 권한은 로그인으로 정해진다.
$FbKey = 'AIzaSyA5IE4j6wvMUd0s0TyLeEOay22ypo83g4Q'
$FbDoc = '/v1/projects/trading-journal0/databases/(default)/documents/journal/main/meta/heat'
$ConfigFile = Join-Path $ConfigDir 'config.json'

$LogFile = Join-Path $ConfigDir 'collector-log.txt'
function Log([string]$m) {
  Write-Host ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $m)
  # 창을 닫은 뒤에도 멈춘 이유를 알 수 있도록 남긴다(1MB를 넘으면 새로 시작)
  try {
    if (-not (Test-Path $ConfigDir)) { New-Item -ItemType Directory -Path $ConfigDir | Out-Null }
    if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 1MB) { Remove-Item $LogFile }
    Add-Content -Path $LogFile -Value ('{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) -Encoding UTF8
  } catch { }
}
# 창을 클릭하면 '선택' 상태가 되어 실행이 멈추는 기능(빠른 편집)을 끄고, 장중에는 자동 절전을 막는다
$script:native = $null
function Initialize-Console {
  try {
    $script:native = Add-Type -Name Native -Namespace Stockview -PassThru -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);
[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f);
'@
    $h = $script:native::GetStdHandle(-10); $m = [uint32]0
    # 0x40 = 빠른 편집, 0x80 = 확장 플래그
    if ($script:native::GetConsoleMode($h, [ref]$m)) { [void]$script:native::SetConsoleMode($h, [uint32](($m -band 4294967231) -bor 0x80)) }
  } catch { $script:native = $null }
}
function Set-Awake([bool]$On) {
  if (-not $script:native) { return }
  try { [void]$script:native::SetThreadExecutionState([uint32]$(if ($On) { 2147483649 } else { 2147483648 })) } catch { }
}
# 쉬는 시간이 예정보다 훨씬 길었다면 그 사이 컴퓨터가 절전 상태였던 것이다
function Rest([double]$Sec) {
  if ($Sec -le 0) { return }
  $from = Get-Date; Start-Sleep -Milliseconds ([int]($Sec * 1000))
  if (((Get-Date) - $from).TotalSeconds -gt $Sec + 60) { Log ('{0:HH:mm:ss}부터 멈춰 있었습니다. 노트북이 절전 상태였던 것으로 보입니다.' -f $from) }
}
function KstNow { [DateTime]::UtcNow.AddHours(9) }
function Num($v) { $n = 0.0; $s = ([string]$v) -replace '[,\s]', ''
  if ([double]::TryParse($s, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { $n } else { 0.0 } }

# ---- 공인 IP: 키움은 등록한 IP(최대 10개)에서만 인증된다 ----
$script:ip = ''
# 키움에는 IPv4(숫자 4묶음)만 등록할 수 있다. api.ipify.org는 IPv4만 알려 준다. IPv6가 오면 쓰지 않는다
function Get-PublicIp {
  try { $v = ([string](Invoke-RestMethod -Uri $IpUrl -TimeoutSec 10)).Trim() } catch { return '' }
  if ($v -match '^\d{1,3}(\.\d{1,3}){3}$') { return $v }
  Log "IPv4 주소를 확인하지 못했습니다(받은 값: $v)."; return ''
}
function Test-KiwoomIPv6 {
  try { $a = @([Net.Dns]::GetHostAddresses(([Uri]$KiwoomUrl).Host) | Where-Object { $_.AddressFamily -eq 'InterNetworkV6' -and -not $_.ToString().StartsWith('64:ff9b:') }) } catch { return }
  if ($a.Count) { Log '이 네트워크에서는 키움에 IPv6로 접속될 수 있습니다. 인증이 안 되면 이 문구를 알려 주세요.' }
}
function Watch-Ip {
  $now = Get-PublicIp; if (-not $now -or $now -eq $script:ip) { return }
  if ($script:ip) { Log "공인 IP가 바뀌었습니다: $($script:ip) -> $now" } else { Log "현재 공인 IP: $now" }
  $script:ip = $now
  if (-not (Test-Path $ConfigDir)) { New-Item -ItemType Directory -Path $ConfigDir | Out-Null }
  Add-Content -Path (Join-Path $ConfigDir 'ip-log.txt') -Value ('{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $now) -Encoding UTF8
}
function Assert-Ip([string]$Msg) {
  if ($Msg -match '80(10|40|50)|8103') { throw "등록되지 않은 IP입니다. 현재 IP $(Get-PublicIp) 를 openapi.kiwoom.com > 계좌 App Key 관리 > IP 등록에 추가해 주세요. ($Msg)" }
}

# ---- 설정: Windows 사용자 계정으로 암호화해 이 컴퓨터에만 저장 ----
function Protect($sec) { ConvertFrom-SecureString $sec }
function Unprotect([string]$s) { (New-Object Net.NetworkCredential('', (ConvertTo-SecureString $s))).Password }
function Read-Setup {
  Write-Host ''
  Write-Host '처음 설정입니다. 입력한 값은 화면에 보이지 않으며, 이 컴퓨터에만 암호화해 저장합니다.'
  $k = Read-Host '1) 키움 앱키(App Key)' -AsSecureString
  $s = Read-Host '2) 키움 시크릿키(Secret Key)' -AsSecureString
  $r = Read-Host '3) 시세판 연결 코드(시세판의 [연결 코드 복사])' -AsSecureString
  foreach ($x in $k, $s, $r) { if ($x.Length -lt 10) { throw '입력값이 비어 있거나 너무 짧습니다. 다시 실행해 주세요.' } }
  if (-not (Test-Path $ConfigDir)) { New-Item -ItemType Directory -Path $ConfigDir | Out-Null }
  @{ appkey = (Protect $k); secret = (Protect $s); link = (Protect $r) } | ConvertTo-Json | Set-Content -Path $ConfigFile -Encoding UTF8
  Log '설정을 저장했습니다.'
}

# ---- HTTP: 한글이 깨지지 않도록 UTF-8로 직접 주고받는다 ----
function Send-Http([string]$Method, [string]$Url, [string]$Body, [string]$Type, [hashtable]$Headers) {
  $q = [Net.HttpWebRequest]::Create($Url); $q.Method = $Method; $q.ContentType = $Type; $q.Timeout = 20000; $q.ReadWriteTimeout = 20000
  if ($Headers) { foreach ($k in $Headers.Keys) { $q.Headers[$k] = $Headers[$k] } }
  $b = [Text.Encoding]::UTF8.GetBytes($Body); $q.ContentLength = $b.Length
  $st = $q.GetRequestStream(); $st.Write($b, 0, $b.Length); $st.Close()
  $status = 0; $res = $null
  try { $res = $q.GetResponse() }
  catch {
    $we = $_.Exception; while ($we -and -not ($we -is [Net.WebException])) { $we = $we.InnerException }
    if (-not $we -or -not $we.Response) { throw }
    $res = $we.Response
  }
  try {
    $status = [int]$res.StatusCode
    $rd = New-Object IO.StreamReader($res.GetResponseStream(), [Text.Encoding]::UTF8); $text = $rd.ReadToEnd(); $rd.Close()
    $json = $null; try { $json = $text | ConvertFrom-Json } catch { }
    return @{ status = $status; json = $json; cont = [string]$res.Headers['cont-yn']; next = [string]$res.Headers['next-key'] }
  } finally { $res.Close() }
}

# ---- 키움 ----
$script:kwToken = $null; $script:kwAt = [DateTime]::MinValue; $script:lastCall = [DateTime]::MinValue
function Get-KiwoomToken([switch]$Force) {
  if (-not $Force -and $script:kwToken -and ([DateTime]::UtcNow - $script:kwAt).TotalHours -lt 6) { return $script:kwToken }
  $body = @{ grant_type = 'client_credentials'; appkey = $script:cfg.appkey; secretkey = $script:cfg.secret } | ConvertTo-Json -Compress
  $r = Send-Http 'POST' "$KiwoomUrl/oauth2/token" $body 'application/json;charset=UTF-8' $null
  if (-not $r.json -or -not $r.json.token) { Assert-Ip ([string]$r.json.return_msg); throw "키움 인증 실패 (HTTP $($r.status)): $($r.json.return_msg) - 앱키와 등록한 IP를 확인해 주세요." }
  $script:kwToken = [string]$r.json.token; $script:kwAt = [DateTime]::UtcNow; return $script:kwToken
}
function Invoke-Kiwoom([string]$Id, [hashtable]$Req, [string]$Cont = 'N', [string]$Next = '', [string]$Path = 'stkinfo') {
  for ($i = 0; $i -lt 5; $i++) {
    # 같은 조회는 초당 1회 정도로 제한되므로 1.1초 간격을 지킨다
    $wait = 1100 - ([DateTime]::UtcNow - $script:lastCall).TotalMilliseconds; if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]$wait) }
    $h = @{ 'authorization' = "Bearer $(Get-KiwoomToken)"; 'api-id' = $Id; 'cont-yn' = $Cont; 'next-key' = $Next }
    $r = Send-Http 'POST' "$KiwoomUrl/api/dostk/$Path" ($Req | ConvertTo-Json -Compress) 'application/json;charset=UTF-8' $h
    $script:lastCall = [DateTime]::UtcNow
    $code = if ($r.json) { [string]$r.json.return_code } else { '' }
    if ($r.status -eq 200 -and $code -eq '0') { return $r }
    if ($r.status -eq 429 -or $code -eq '5') { Start-Sleep -Seconds (2 * ($i + 1)); continue }
    if ($r.status -eq 401 -or $code -eq '3') { if ($i -ge 1) { Assert-Ip ([string]$r.json.return_msg) }; if ($i -ge 2) { throw "키움 인증 오류: $($r.json.return_msg)" }; [void](Get-KiwoomToken -Force); continue }
    throw "키움 조회 실패 $Id (HTTP $($r.status), 코드 $code): $($r.json.return_msg)"
  }
  throw "키움 호출 제한이 계속됩니다 ($Id)"
}
function Get-Universe([string]$Market) {
  $all = New-Object Collections.ArrayList; $cont = 'N'; $next = ''
  do {
    $r = Invoke-Kiwoom 'ka10099' @{ mrkt_tp = $Market } $cont $next
    foreach ($s in $r.json.list) {
      $code = [string]$s.code
      # ETF·ETN 등이 섞여 오면 업종명이 없으므로 제외
      if ($code -notmatch '^[0-9A-Z]{6}$' -or -not ([string]$s.upName).Trim()) { continue }
      $cap = [Math]::Abs((Num $s.listCount)) * [Math]::Abs((Num $s.lastPrice)) / 1e8
      if ($cap -gt 0) { [void]$all.Add([pscustomobject]@{ code = $code; name = ([string]$s.name).Trim(); sector = ([string]$s.upName).Trim(); cap = $cap }) }
    }
    $cont = $r.cont; $next = $r.next
  } while ($cont -eq 'Y' -and $next)
  $list = @($all | Sort-Object cap -Descending | Select-Object -First $Top)
  if ($list.Count -lt 20) { throw "종목 목록이 너무 적습니다(시장 $Market, $($list.Count)개)." }
  return $list
}
# 코스피·코스닥 지수. 실패해도 종목 시세는 그대로 올린다
$script:indexError = ''
function Get-Index {
  $out = [ordered]@{}
  try {
    foreach ($x in @('kospi', '0', '001'), @('kosdaq', '1', '101')) {
      $j = (Invoke-Kiwoom 'ka20001' @{ mrkt_tp = $x[1]; inds_cd = $x[2] } 'N' '' 'sect').json
      $v = [Math]::Abs((Num $j.cur_prc)); if ($v -le 0) { throw "지수 값이 비어 있습니다($($x[0]))." }
      # [지수, 등락폭, 등락률]
      $out[$x[0]] = @($v, [Math]::Abs((Num $j.pred_pre)), (Num $j.flu_rt))
    }
    $script:indexError = ''
  } catch { if ($script:indexError -ne $_.Exception.Message) { $script:indexError = $_.Exception.Message; Log "지수를 받지 못했습니다: $($script:indexError)" } }
  return $out
}
$script:batch = 100
function Get-Quotes($Codes) {
  $out = @{}; $i = 0
  while ($i -lt $Codes.Count) {
    $n = [Math]::Min($script:batch, $Codes.Count - $i); $part = @($Codes[$i..($i + $n - 1)])
    $rows = @(); $err = $null
    try { $rows = @((Invoke-Kiwoom 'ka10095' @{ stk_cd = ($part -join '|') }).json.atn_stk_infr | Where-Object { $_ }) } catch { $err = $_ }
    # 한 번에 받을 수 있는 종목 수는 문서에 없다. 모자라게 오면 절반씩 줄여 맞춘다
    if (($err -or $rows.Count -lt $n * 0.9) -and $script:batch -gt 20) { $script:batch = [Math]::Max(20, [int]($script:batch / 2)); Log "한 번에 조회하는 종목 수를 $($script:batch)개로 줄입니다."; continue }
    if ($err) { throw $err }
    foreach ($q in $rows) { $out[(([string]$q.stk_cd) -replace '_.*$', '')] = $q }
    $i += $n
  }
  return $out
}

# ---- 저장소(Firebase) ----
$script:idToken = $null; $script:idAt = [DateTime]::MinValue
function Get-IdToken {
  if ($script:idToken -and ([DateTime]::UtcNow - $script:idAt).TotalMinutes -lt 50) { return $script:idToken }
  $r = Send-Http 'POST' "$TokenUrl/v1/token?key=$FbKey" ('grant_type=refresh_token&refresh_token=' + [Uri]::EscapeDataString($script:cfg.link)) 'application/x-www-form-urlencoded' $null
  if (-not $r.json -or -not $r.json.id_token) { throw "저장소 로그인 실패 (HTTP $($r.status)): $($r.json.error.message) - setup.bat을 실행해 연결 코드를 다시 넣어 주세요." }
  $script:idToken = [string]$r.json.id_token; $script:idAt = [DateTime]::UtcNow; return $script:idToken
}
function Save-Heat([string]$Day, [bool]$Closed, $Data) {
  $ts = [string][long](([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalMilliseconds)
  $body = @{ fields = @{ ts = @{ integerValue = $ts }; day = @{ stringValue = $Day }; closed = @{ booleanValue = $Closed }
      data = @{ stringValue = ($Data | ConvertTo-Json -Depth 6 -Compress) } } } | ConvertTo-Json -Depth 6 -Compress
  # Windows PowerShell의 .NET은 PATCH를 그대로 지원한다
  $r = Send-Http 'PATCH' "$StoreUrl$FbDoc" $body 'application/json' @{ 'authorization' = "Bearer $(Get-IdToken)" }
  if ($r.status -ne 200) { if ($r.status -eq 401) { $script:idToken = $null }; throw "저장소 쓰기 실패 (HTTP $($r.status)): $($r.json.error.message)" }
}

# ---- 한 번 수집 ----
$script:uni = $null; $script:uniDay = ''
function Update-Heat {
  $now = KstNow; $today = $now.ToString('yyyy-MM-dd')
  if ($script:uniDay -ne $today) {
    Log '종목 목록(업종·상장주식수)을 받는 중입니다.'
    $script:uni = [ordered]@{ kospi = @(Get-Universe '0'); kosdaq = @(Get-Universe '10') }; $script:uniDay = $today
  }
  $codes = @($script:uni.kospi + $script:uni.kosdaq | ForEach-Object { $_.code })
  $q = Get-Quotes $codes
  # 휴장일이면 시세의 날짜가 오늘이 아니다
  $d = if ($q['005930']) { [string]$q['005930'].dt } else { '' }
  $day = if ($d -match '^20\d{6}$') { $d.Substring(0, 4) + '-' + $d.Substring(4, 2) + '-' + $d.Substring(6, 2) } else { $today }
  $data = [ordered]@{}; $got = 0
  foreach ($m in $script:uni.Keys) {
    $secs = New-Object Collections.ArrayList; $rows = New-Object Collections.ArrayList
    foreach ($s in $script:uni[$m]) {
      $x = $q[$s.code]; if (-not $x) { continue }
      $price = [Math]::Abs((Num $x.cur_prc)); if ($price -le 0) { continue }
      $cap = Num $x.mac; if ($cap -le 0) { $cap = $s.cap }
      $si = $secs.IndexOf($s.sector); if ($si -lt 0) { $si = $secs.Add($s.sector) }
      [void]$rows.Add(@($s.code, $s.name, $si, [long]$cap, [long]$price, [Math]::Round((Num $x.flu_rt), 2))); $got++
    }
    $data[$m] = [ordered]@{ sectors = @($secs); rows = @($rows) }
  }
  if ($got -lt $codes.Count * 0.5) { throw "받은 시세가 너무 적습니다($got/$($codes.Count))." }
  $idx = Get-Index; if ($idx.Count) { $data['index'] = $idx }
  $data['ver'] = $Version; if ($script:indexError) { $data['indexError'] = $script:indexError }
  $closed = ($day -ne $today) -or ($now.TimeOfDay -ge [TimeSpan]'15:32')
  Save-Heat $day $closed $data
  Log ("{0}종목 갱신, 지수 {1}{2}" -f $got, $(if ($idx.Count) { '정상' } else { '없음' }), $(if ($closed) { ' (장 마감 기준)' } else { '' }))
  return $closed
}

# ---- 실행 ----
if ($IpOnly) {
  Log "공인 IP가 바뀌는지 5분마다 확인합니다. 기록: $(Join-Path $ConfigDir 'ip-log.txt')"
  while ($true) { Watch-Ip; if ($Once) { exit 0 }; Start-Sleep -Seconds 300 }
}
if ($Every -lt 15) { $Every = 15 }
$mutex = New-Object Threading.Mutex($false, 'DazzStockviewCollector')
if (-not $mutex.WaitOne(0)) { Write-Host '이전 수집기가 아직 실행 중이라 새 수집기를 시작하지 못했습니다. 열려 있는 다른 수집기 창을 모두 닫고 start.bat을 다시 실행해 주세요.'; exit 1 }
if ($Setup -or -not (Test-Path $ConfigFile)) { Read-Setup }
$c = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
$script:cfg = @{ appkey = (Unprotect $c.appkey); secret = (Unprotect $c.secret); link = (Unprotect $c.link) }
if ($Once) { [void](Update-Heat); exit 0 }
Initialize-Console; Watch-Ip; Test-KiwoomIPv6
Log "수집기 v${Version}을 시작합니다. 평일 09:00~15:35에 ${Every}초마다 갱신합니다. 이 창을 닫으면 멈춥니다."
$doneDay = ''; $fails = 0; $idle = $false
while ($true) {
  $now = KstNow; $today = $now.ToString('yyyy-MM-dd'); $t = $now.TimeOfDay
  $weekday = $now.DayOfWeek -ne 'Saturday' -and $now.DayOfWeek -ne 'Sunday'
  # 장 시작 전에는 쉬고, 마감 뒤에는 종가를 한 번만 올린다(마감 뒤에 켜도 동일)
  if (-not $weekday -or $t -lt [TimeSpan]'09:00' -or $doneDay -eq $today) {
    if (-not $idle) { Log '장 시간이 아니어서 대기합니다.'; $idle = $true; Set-Awake $false }
    Rest 30; continue
  }
  $idle = $false; Set-Awake $true; $began = [DateTime]::UtcNow; $pause = $Every
  try { $closed = Update-Heat; $fails = 0; if ($closed) { $doneDay = $today } }
  catch { $fails++; Log "오류: $($_.Exception.Message)"; try { Watch-Ip } catch { }; $pause = [Math]::Min(300, $Every * [Math]::Pow(2, [Math]::Min($fails, 4))) }
  Rest ($pause - ([DateTime]::UtcNow - $began).TotalSeconds)
}
