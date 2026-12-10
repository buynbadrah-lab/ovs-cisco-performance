@echo off
setlocal EnableExtensions DisableDelayedExpansion
title Switch Research V2.1.1 - single-file laboratory controller
set "SR_SELF=%~f0"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; $t=[IO.File]::ReadAllText($env:SR_SELF); $m=[regex]::Match($t,'(?m)^#===SWITCHRESEARCH_POWERSHELL_PAYLOAD===\r?$'); if(-not $m.Success){throw 'Embedded script missing.'}; & ([scriptblock]::Create($t.Substring($m.Index+$m.Length)))"
set "SR_RC=%ERRORLEVEL%"
if not "%SR_RC%"=="0" echo Startup stopped. Read the error above.
pause
exit /b %SR_RC%
#===SWITCHRESEARCH_POWERSHELL_PAYLOAD===
# SWITCH RESEARCH V2 | reproducible Layer 2 comparative measurement
# Windows PowerShell 5.1; identical executable, plan and computers for both DUTs.
# Roles are inferred from the assigned lab IPv4, never from CMD ERRORLEVEL.
# No third-party downloads, permanent execution-policy changes or global firewall changes.
# Only run on the isolated 192.168.100.0/24 research network.
# Research scope: end-to-end RTT, application goodput, UDP jitter and datagram loss.
# Not a claim of RFC 2544 certification or switch-only one-way latency.
# PRTG raw CSV: https://manuals.paessler.com/historic_data.htm
# iperf3 options: https://software.es.net/iperf/invoking.html
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$script:Version = '2.1.1'
$script:Self = $env:SR_SELF
$script:Root = Join-Path $env:USERPROFILE 'SwitchResearch_V2'
$script:Target = '192.168.100.20'
$script:Controller = '192.168.100.10'
$script:Peer3 = '192.168.100.30'
$script:ControlPort = 5210
$script:Rest = 60
$script:Rules = @()
$script:Servers = @()
$script:Active = $null
$script:PrtgKey = $null
$script:PrtgSensors = @()
$script:PrtgBase = 'http://127.0.0.1'
$script:Fatal = $false
$script:Plan = @(
@'
ID,Name,Mode,Seconds,Bitrate,Payload,FrameBytes
T01,Idle,idle,300,0,0,0
T02,TCP_Forward,tcp,300,0,0,0
T03,TCP_Reverse,reverse,300,0,0,0
T04,UDP_20M,udp,300,20000000,1472,1518
T05,UDP_50M,udp,300,50000000,1472,1518
T06,UDP_60M,udp,300,60000000,1472,1518
T07,UDP_80M,udp,300,80000000,1472,1518
T08,UDP_90M,udp,300,90000000,1472,1518
T09,Frame_64B,udp,300,17142857,18,64
T10,Frame_256B,udp,300,60869565,210,256
T11,Frame_1518B,udp,300,76566970,1472,1518
T12,Bidir_50M,bidir,300,50000000,1472,1518
T13,Bidir_90M,bidir,300,90000000,1472,1518
T14,Congestion_30M,congestion,300,30000000,1472,1518
T15,Congestion_70M,congestion,300,70000000,1472,1518
T16,Stability_90M,udp,1800,90000000,1472,1518
'@ | ConvertFrom-Csv
)
function UtcNow { [DateTimeOffset]::UtcNow.ToString('o') }
function Stamp { [DateTime]::UtcNow.ToString('yyyyMMdd_HHmmss_fff') }
function MkDir([string]$Path) { [void](New-Item -ItemType Directory -Force -Path $Path) }
function SaveJson($Value,[string]$Path) { $Value | ConvertTo-Json -Depth 40 | Set-Content -LiteralPath $Path -Encoding UTF8 }
function ReadJson([string]$Path) { Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json }
function Say([string]$Message) { Write-Host $Message -ForegroundColor Cyan }
function AskYes([string]$Question) { return ((Read-Host "$Question [Y/N]") -match '^(y|yes)$') }
function GetTest([string]$Id) {
    $item = @($script:Plan | Where-Object { $_.ID -eq $Id })
    if($item.Count -ne 1){ throw "Unknown test ID: $Id" }
    return $item[0]
}
function ConfirmPlan {
    if($script:Plan.Count -ne 16){ throw 'Internal test-plan error.' }
    if(($script:Plan | Measure-Object -Property Seconds -Sum).Sum -ne 6300){ throw 'Internal duration error.' }
    foreach($t in $script:Plan){
        if([int]$t.FrameBytes -gt 0){
            if([int]$t.Payload + 46 -ne [int]$t.FrameBytes){ throw "Frame size mismatch: $($t.ID)" }
        }
    }
}
function GetLabAdapter {
    $found = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -in @('192.168.100.10','192.168.100.20','192.168.100.30') })
    if($found.Count -ne 1){ throw 'Set exactly one lab IPv4: PC1=.10, PC2=.20, PC3=.30 (192.168.100.0/24). Then restart.' }
    $ip = $found[0]
    $nic = @(Get-NetAdapter | Where-Object { $_.ifIndex -eq $ip.InterfaceIndex })
    if($nic.Count -ne 1){ throw 'Lab IP is not on a single usable network adapter.' }
    $mtu = Get-NetIPInterface -InterfaceIndex $ip.InterfaceIndex -AddressFamily IPv4
    if($nic[0].Status -ne 'Up'){ throw "Lab adapter $($nic[0].Name) is not Up." }
    if(($nic[0].LinkSpeed -ne '100 Mbps') -and ([string]$nic[0].ReceiveLinkSpeed -ne '100000000')){ throw "Lab adapter $($nic[0].Name) speed is $($nic[0].LinkSpeed); require 100 Mbps." }
    if([int]$ip.PrefixLength -ne 24 -or [int]$mtu.NlMtu -ne 1500){ throw "Require /24 and MTU 1500; found /$($ip.PrefixLength) MTU=$($mtu.NlMtu)." }
    if($null -ne $nic[0].FullDuplex -and $nic[0].FullDuplex -eq $false){ throw 'Lab adapter reports half duplex. Fix link before testing.' }
    $roleName = switch($ip.IPAddress){ '192.168.100.10' {'PC1'} '192.168.100.20' {'PC2'} '192.168.100.30' {'PC3'} }
    return [pscustomobject]@{ Role=$roleName; IP=$ip.IPAddress; Name=$nic[0].Name; IfIndex=$ip.InterfaceIndex; Speed=$nic[0].LinkSpeed; Duplex=$nic[0].FullDuplex; MTU=$mtu.NlMtu; Prefix=$ip.PrefixLength; MAC=$nic[0].MacAddress }
}
function LocateIperf {
    $dest = Join-Path $script:Root 'tools'
    MkDir $dest
    $local = Join-Path $dest 'iperf3.exe'
    if(!(Test-Path -LiteralPath $local -PathType Leaf)){
        $known = @(
            (Join-Path (Split-Path -Parent $script:Self) 'iperf3.exe'),
            (Join-Path (Split-Path -Parent $script:Self) 'tools\iperf3.exe'),
            'C:\SwitchResearch_Lab\SwitchResearch\tools\iperf3.exe',
            'C:\SwitchResearch\tools\iperf3.exe',
            (Join-Path $env:USERPROFILE 'Downloads\iperf3.22_64\iperf3.22\iperf3.exe')
        )
        $source = $known | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
        if(!$source){
            $cmd = Get-Command iperf3.exe -ErrorAction SilentlyContinue
            if($cmd){ $source = $cmd.Source }
        }
        if(!$source){
            $dl = Join-Path $env:USERPROFILE 'Downloads'
            if(Test-Path $dl){
                $files = @(Get-ChildItem -LiteralPath $dl -Filter iperf3.exe -File -Recurse -ErrorAction SilentlyContinue)
                if($files.Count -eq 1){ $source = $files[0].FullName }
                elseif($files.Count -gt 1){
                    for($n=0;$n -lt $files.Count;$n++){ Write-Host "$($n+1). $($files[$n].FullName)" }
                    $pick = Read-Host 'Select the SAME trusted iperf3 build on all PCs'
                    if($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $files.Count){ $source = $files[[int]$pick-1].FullName }
                }
            }
        }
        if(!$source){
            $source = (Read-Host 'Enter full path of existing iperf3.exe (no new download required)').Trim('"')
            if([string]::IsNullOrWhiteSpace($source)){ throw 'No iPerf3 path entered. Locate the trusted iperf3.exe and reopen.' }
            if(Test-Path -LiteralPath $source -PathType Container){ $source = Join-Path $source 'iperf3.exe' }
        }
        if(!(Test-Path -LiteralPath $source -PathType Leaf)){ throw 'iperf3.exe not found. Put the trusted iperf3.exe and its DLLs in the tools directory.' }
        Say "Copying existing iPerf3 from $source"
        $srcdir = Split-Path -Parent $source
        Copy-Item -LiteralPath $source -Destination $local
        Get-ChildItem -LiteralPath $srcdir -File -Filter '*.dll' | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $dest -Force }
    }
    $script:Exe = $local
    $text = (& $script:Exe --version | Out-String).Trim()
    if($LASTEXITCODE -ne 0 -or $text -notmatch 'iperf\s+3\.') { throw 'iPerf3 failed to start. Check matching DLLs and tools folder.' }
    $script:IperfVersion = ($text -split '\r?\n')[0]
    $script:IperfDetails = $text
    $script:IperfHash = (Get-FileHash -LiteralPath $script:Exe -Algorithm SHA256).Hash
    $script:BinaryHashes = @(Get-ChildItem -LiteralPath $dest -File | Where-Object { $_.Extension -in @('.exe','.dll') } | Sort-Object Name | ForEach-Object { [pscustomobject]@{Name=$_.Name; SHA256=(Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash} })
    $script:BinarySignature = ($script:BinaryHashes | ForEach-Object { $_.Name + ':' + $_.SHA256 }) -join ';'
    $helpText = (& $script:Exe --help | Out-String)
    if($helpText -notmatch '--bidir' -or $helpText -notmatch '--udp-counters-64bit'){ throw 'This iPerf3 build lacks required --bidir or --udp-counters-64bit support.' }
    Say "$script:IperfVersion verified."
}
function InstallLocal {
    MkDir $script:Root
    MkDir (Join-Path $script:Root 'appendix')
    $script:ScriptHash = (Get-FileHash -LiteralPath $script:Self -Algorithm SHA256).Hash
    $copy = Join-Path $script:Root 'START_SwitchResearch_V2.cmd'
    if([IO.Path]::GetFullPath($copy) -ne [IO.Path]::GetFullPath($script:Self)){
        if(!(Test-Path $copy)){ Copy-Item -LiteralPath $script:Self -Destination $copy }
        elseif((Get-FileHash -LiteralPath $copy -Algorithm SHA256).Hash -ne $script:ScriptHash){
            Copy-Item -LiteralPath $copy -Destination (Join-Path $script:Root ("previous_"+(Stamp)+'.cmd'))
            Copy-Item -LiteralPath $script:Self -Destination $copy -Force
        }
    }
    $arc = Join-Path $script:Root ('appendix\script_'+$script:ScriptHash.Substring(0,12)+'.cmd')
    if(!(Test-Path $arc)){ Copy-Item -LiteralPath $script:Self -Destination $arc }
    $script:Plan | Export-Csv -LiteralPath (Join-Path $script:Root 'appendix\test-plan.csv') -NoTypeInformation -Encoding UTF8
    @'
Research: OVS on Raspberry Pi 3 Model B vs Cisco Catalyst 2960.
Identical PCs, cabling, VLAN (untagged), IPv4, MTU 1500 and 100 Mbps full duplex.
Confirm both switch-side link speed and duplex. Disable extra OVS flow export during comparative runs.
T01-T15: 300 s each; T16: 1800 s. 60 s between tests. One planned series: 105+15 min per DUT, plus overhead.
TCP: single stream, forward/reverse. UDP: application payload rate. Each bidirectional/congestion rate is per stream.
Frame test (FCS included): frame=UDP payload+46; wire=payload bitrate*(frame+20)/payload. Nominal wire load 80 Mbps.
FPS estimate: received UDP payload bytes / payload size / receiver duration, NOT a hardware frame counter.
RTT: ICMP echo, 32 bytes, 1/s, timeout 800 ms; millisecond resolution. Includes both endpoint stacks and round trip.
UDP jitter/loss: receiver summary from iPerf3. TCP retransmits are not UDP packet loss; unavailable metrics remain blank.
One-second intervals are time samples, NOT independent repeated trials. R02 etc. are independent planned repeats.
Congestion: two iPerf clients (PC1, PC3) to PC2 ports 5201 and 5202. Control acknowledgement bounds launch skew, not hardware timestamps.
PRTG: identical sensor types and intervals where available; raw data avg=0; verify PRTG server timezone and sensor/channel units.
PRTG CPU/RAM on Cisco is management-processor resource, not ASIC usage. Temperature and per-core only if sensors exist.
If hardware supports different monitoring features, report separately. A PRTG Ping sensor targets the switch, not PC2 RTT.
Keep all failed attempts. COMPLETE means script checks passed, not guaranteed scientific validity. Inspect JSON, actual offered rates and PRTG coverage.
PRTG API key is memory-only. Do not publish credentials, private logs or sensitive configuration without review.
Switch-side preflight (manual; save output under environment):
OVS: ovs-vsctl show; ovs-ofctl -O OpenFlow13 dump-flows br-lab; ovs-vsctl get Bridge br-lab netflow; ip -br addr; lsusb -t; ethtool for all data ports; date -Iseconds.
Cisco: show version; show interfaces status; show interfaces counters errors; show spanning-tree vlan 1; show ip interface brief; show clock.
References: https://software.es.net/iperf/invoking.html ; https://manuals.paessler.com/historic_data.htm ; https://manuals.paessler.com/http_api.htm
'@ | Set-Content -LiteralPath (Join-Path $script:Root 'appendix\methodology.txt') -Encoding UTF8
}
function PingOnce([string]$Address){
    $p = [Net.NetworkInformation.Ping]::new()
    try { return ($p.Send($Address,1000).Status -eq 'Success') } catch { return $false } finally { $p.Dispose() }
}
function SelectSession {
    $script:Lab = GetLabAdapter
    $script:Role = $script:Lab.Role
    $script:IP = $script:Lab.IP
    Write-Host "Detected: $script:Role ($script:IP) | $($script:Lab.Speed) | MTU $($script:Lab.MTU)" -ForegroundColor Green
    while($true){
        Write-Host '1. OVS   (192.168.100.1)'
        Write-Host '2. Cisco (192.168.100.2)'
        $d = Read-Host 'Which switch is physically connected? [1/2]'
        if($d -eq '1'){ $script:Device='OVS'; $script:Mgmt='192.168.100.1'; break }
        if($d -eq '2'){ $script:Device='Cisco'; $script:Mgmt='192.168.100.2'; break }
    }
    do { $r = Read-Host 'Run ID [R01] (new independent repeat: R02 etc.)'; if(!$r){$r='R01'}; $r=$r.ToUpperInvariant() } until($r -match '^R[0-9]{2,4}$')
    $script:RunId = $r
    $script:RunRoot = Join-Path $script:Root ("results\$script:Device\$script:RunId")
    $script:RoleRoot = Join-Path $script:RunRoot $script:Role
    MkDir $script:RoleRoot
    MkDir (Join-Path $script:RoleRoot 'environment')
    if($script:Role -eq 'PC3'){ MkDir (Join-Path $script:RoleRoot 'PRTG') }
    if(!(PingOnce $script:Mgmt)){ throw "Cannot ping selected switch management IP $script:Mgmt. Check correct switch, IP and cabling." }
    $other = if($script:Device -eq 'OVS'){'192.168.100.2'}else{'192.168.100.1'}
    if(PingOnce $other){ throw "Both switch management addresses respond. Isolate the selected DUT before testing." }
    if(!(AskYes 'Confirm switch-side 100 Mbps Full Duplex, same VLAN/MTU, correct DUT and lab cabling')){ throw 'Preflight not confirmed. Fix conditions then reopen.' }
}
function SaveEnvironment {
    $script:Lab = GetLabAdapter
    $data = [ordered]@{Version=$script:Version; ScriptSHA256=$script:ScriptHash; Device=$script:Device; RunId=$script:RunId; Role=$script:Role; UTC=(UtcNow); Local=[DateTimeOffset]::Now.ToString('o'); TimeZone=[TimeZoneInfo]::Local.Id; Hostname=$env:COMPUTERNAME; Lab=$script:Lab; IperfVersion=$script:IperfVersion; IperfSHA256=$script:IperfHash; Binaries=$script:BinaryHashes; BinarySignature=$script:BinarySignature }
    $e = Join-Path $script:RoleRoot ('environment\'+(Stamp))
    MkDir $e
    SaveJson $data (Join-Path $e 'environment.json')
    $script:IperfDetails | Set-Content -LiteralPath (Join-Path $e 'iperf-version.txt') -Encoding UTF8
    ipconfig /all | Set-Content -LiteralPath (Join-Path $e 'ipconfig.txt') -Encoding UTF8
    Get-NetAdapter | Format-List * | Out-String -Width 220 | Set-Content -LiteralPath (Join-Path $e 'adapters.txt') -Encoding UTF8
    Get-NetAdapterAdvancedProperty -Name $script:Lab.Name -ErrorAction SilentlyContinue | Format-Table -AutoSize | Out-String -Width 200 | Set-Content -LiteralPath (Join-Path $e 'adapter-properties.txt') -Encoding UTF8
    Get-NetIPInterface -InterfaceIndex $script:Lab.IfIndex | Format-List * | Out-String -Width 180 | Set-Content -LiteralPath (Join-Path $e 'ip-interface.txt') -Encoding UTF8
    $script:Environment = $data
    Say "Environment saved: $e"
}
function SaveNicStats([string]$File){
    try { Get-NetAdapterStatistics -Name $script:Lab.Name | Select-Object * | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $File -Encoding UTF8 } catch { Write-Warning 'NIC statistics not available.' }
}
function TestFolder($Test){ Join-Path $script:RoleRoot ($Test.ID+'_'+$Test.Name) }
function NewAttempt($Test){
    $base = TestFolder $Test; MkDir $base
    for($i=1;$i -le 999;$i++){
        $name = 'A{0:00}' -f $i; $path=Join-Path $base $name
        if(!(Test-Path -LiteralPath $path)){
            [void](New-Item -ItemType Directory -Path $path)
            return $path
        }
    }
    throw 'Attempt limit reached.'
}
function HasComplete($Test){
    $base=TestFolder $Test
    if(!(Test-Path $base)){return $false}
    foreach($a in @(Get-ChildItem -LiteralPath $base -Directory -ErrorAction SilentlyContinue | Where-Object Name -match '^A\d{2,3}$')){
        $f=Join-Path $a.FullName 'summary.json'
        if(Test-Path $f){try{$v=ReadJson $f;if($v.Status -eq 'COMPLETE' -and $v.Role -eq $script:Role -and $v.ID -eq $Test.ID){return $true}}catch{}}
    }
    return $false
}
function IperfArgs($Test,[int]$Port,[int]$Override=0){
    $duration = if($Override -gt 0){$Override}else{[int]$Test.Seconds}
    $a = @('-4','-c',$script:Target,'-B',$script:IP,'-p',[string]$Port,'-P','1','-t',[string]$duration,'-i','1','-J')
    if($Test.Mode -in @('udp','bidir','congestion')){ $a += @('-u','-b',[string]$Test.Bitrate,'-l',[string]$Test.Payload,'--udp-counters-64bit') }
    if($Test.Mode -eq 'reverse'){$a+='-R'}
    if($Test.Mode -eq 'bidir'){$a+='--bidir'}
    return $a
}
function StartIperf($Test,[string]$Dir,[int]$Port,[int]$Override=0){
    $a = @(IperfArgs $Test $Port $Override)
    ('iperf3.exe '+($a -join ' ')) | Set-Content -LiteralPath (Join-Path $Dir 'command.txt') -Encoding UTF8
    $p = Start-Process -FilePath $script:Exe -ArgumentList $a -NoNewWindow -PassThru -RedirectStandardOutput (Join-Path $Dir 'iperf.json') -RedirectStandardError (Join-Path $Dir 'iperf-stderr.txt')
    # Windows PowerShell Start-Process can lose the exit code unless the native handle is cached while running (PowerShell issue #5421).
    $cachedHandle = $p.Handle
    if($null -eq $cachedHandle -or $cachedHandle -eq [IntPtr]::Zero){ StopOwned $p; throw "Cannot retain iPerf3 process handle. Inspect $Dir" }
    return $p
}
function StopOwned($Process){ if($Process){ try{ if(!$Process.HasExited){$Process.Kill(); [void]$Process.WaitForExit(5000)} }catch{} } }
function ReadIperf([string]$Dir,$Process){
    if(!$Process.HasExited){ throw 'iPerf3 process still running.' }
    $Process.WaitForExit()
    $file=Join-Path $Dir 'iperf.json'
    if(!(Test-Path $file)){throw 'iPerf3 JSON missing.'}
    $code = $Process.ExitCode
    $stderr = Join-Path $Dir 'iperf-stderr.txt'
    $detail = if(Test-Path -LiteralPath $stderr){ (Get-Content -LiteralPath $stderr -Tail 6) -join ' ' }else{''}
    try{ $j=ReadJson $file }catch{ throw "Invalid iPerf3 JSON (exit=$code). $detail | Logs: $Dir" }
    if($null -eq $code){ throw "iPerf3 exit code unavailable; refusing to mark result COMPLETE. $detail | Logs: $Dir" }
    if($code -ne 0 -or $j.error -or !$j.end){ throw "iPerf3 failed (exit=$code): $($j.error). $detail | Logs: $Dir" }
    return $j
}
function FlowRow($Test,$Json,[string]$DirName,[string]$SentName,[string]$RecvName){
    $sent=$Json.end.PSObject.Properties[$SentName]; $recv=$Json.end.PSObject.Properties[$RecvName]
    if(!$sent -or !$recv -or $null -eq $recv.Value.bits_per_second -or [double]$recv.Value.seconds -le 0){throw "Missing iPerf receiver/sender summary: $RecvName"}
    $s=$sent.Value; $r=$recv.Value; $udp=($Test.Mode -in @('udp','bidir','congestion'))
    if($udp -and ($null -eq $r.jitter_ms -or $null -eq $r.lost_packets -or $null -eq $r.lost_percent -or $null -eq $r.packets)){throw 'UDP receiver statistics incomplete.'}
    return [pscustomobject][ordered]@{
        Direction=$DirName; TargetPayload_bps=if($udp){[long]$Test.Bitrate}else{$null}; Sender_bps=[double]$s.bits_per_second; Receiver_bps=[double]$r.bits_per_second
        Sender_seconds=$s.seconds; Receiver_seconds=$r.seconds; Receiver_bytes=$r.bytes; Jitter_ms=if($udp){$r.jitter_ms}else{$null}
        UDP_lost_packets=if($udp){$r.lost_packets}else{$null}; UDP_reported_packets=if($udp){$r.packets}else{$null}; UDP_loss_pct=if($udp){$r.lost_percent}else{$null}
        TCP_retransmits=if(!$udp){$s.retransmits}else{$null}; NominalFrame_bytes=if($udp){[int]$Test.FrameBytes}else{$null}
        EstimatedRxDatagramsPerSec=if($udp){[double]$r.bytes/[int]$Test.Payload/[double]$r.seconds}else{$null}
        EstimatedSenderWire_bps=if($udp){[double]$s.bits_per_second*([int]$Test.FrameBytes+20)/[int]$Test.Payload}else{$null}
    }
}
function ParseFlows($Test,$Json){
    $dir = if($Test.Mode -eq 'reverse'){'PC2_to_PC1'}elseif($script:Role -eq 'PC3'){'PC3_to_PC2'}else{'PC1_to_PC2'}
    FlowRow $Test $Json $dir 'sum_sent' 'sum_received'
    if($Test.Mode -eq 'bidir'){ FlowRow $Test $Json 'PC2_to_PC1' 'sum_sent_bidir_reverse' 'sum_received_bidir_reverse' }
}
function PingSeries([int]$Seconds,[string]$Dir,$Process){
    $p=[Net.NetworkInformation.Ping]::new(); $buf=[byte[]]::new(32)
    $rows=[Collections.Generic.List[object]]::new(); $sw=[Diagnostics.Stopwatch]::StartNew()
    $csv=Join-Path $Dir 'ping.csv'; $w=[IO.StreamWriter]::new($csv,$false,[Text.UTF8Encoding]::new($true))
    $w.WriteLine('Sequence,UTC,Status,RTT_ms'); $w.Flush()
    try{
        for($i=0;$i -lt $Seconds;$i++){
            $ms=1000*$i-$sw.ElapsedMilliseconds
            if($ms -gt 0){Start-Sleep -Milliseconds ([int]$ms)}
            if($Process -and $Process.HasExited -and $sw.ElapsedMilliseconds -lt 1000*($Seconds-2)){throw 'iPerf3 ended prematurely; inspect its JSON/stderr.'}
            $stamp=UtcNow; $status='Exception'; $rtt=$null
            if($sw.ElapsedMilliseconds -gt 1000*$i+950){ $status='MissedSchedule' }
            else{ try{ $reply=$p.Send($script:Target,800,$buf); $status=[string]$reply.Status; if($status -eq 'Success'){$rtt=$reply.RoundtripTime} }catch{} }
            $row=[pscustomobject]@{Sequence=$i+1; UTC=$stamp; Status=$status; RTT_ms=$rtt}
            $rows.Add($row); $w.WriteLine("$($i+1),$stamp,$status,$rtt"); $w.Flush()
            if(($i+1)%30 -eq 0 -or $i -eq 0){ Write-Host "  $($i+1) / $Seconds seconds sampled" }
        }
        $remain=1000*$Seconds-$sw.ElapsedMilliseconds; if($remain -gt 0){Start-Sleep -Milliseconds ([int]$remain)}
    }finally{ $w.Dispose(); $p.Dispose(); Write-Progress -Activity 'Measuring ICMP RTT and iPerf3' -Completed }
    $sent=@($rows|Where-Object Status -notin @('MissedSchedule','Exception')); $ok=@($sent|Where-Object Status -eq 'Success'); $v=@($ok|ForEach-Object {[double]$_.RTT_ms}|Sort-Object)
    $mean=if($v.Count){($v|Measure-Object -Average).Average}else{$null}; $sd=$null
    if($v.Count -gt 1){$ss=0.0;foreach($x in $v){$ss+=[Math]::Pow($x-$mean,2)};$sd=[Math]::Sqrt($ss/($v.Count-1))}
    return [pscustomobject][ordered]@{Scheduled=$Seconds; Sent=$sent.Count; Received=$ok.Count; MissingSamples=$Seconds-$sent.Count; Loss_pct=if($sent.Count){100.0*($sent.Count-$ok.Count)/$sent.Count}else{$null}; Mean_ms=$mean; Min_ms=if($v.Count){$v[0]}else{$null}; Max_ms=if($v.Count){$v[-1]}else{$null}; P95_ms=if($v.Count){$v[[int][Math]::Ceiling(.95*$v.Count)-1]}else{$null}; SD_ms=$sd}
}
function SaveResult($Meta,[string]$Dir){
    $row=[pscustomobject][ordered]@{Version=$script:Version; Device=$script:Device; RunId=$script:RunId; Role=$script:Role; ID=$Meta.ID; Name=$Meta.Name; Attempt=(Split-Path -Leaf $Dir); Status=$Meta.Status; PlannedSeconds=$Meta.Seconds; StartUTC=$Meta.StartUTC; EndUTC=$Meta.EndUTC; Error=$Meta.Error; Folder=$Dir}
    $row|Export-Csv -LiteralPath (Join-Path $script:RoleRoot 'manifest.csv') -Append -NoTypeInformation -Encoding UTF8
    $flowfile=Join-Path $Dir 'flows.csv'
    if(@($Meta.Flows).Count -gt 0){ $Meta.Flows | Export-Csv -LiteralPath $flowfile -NoTypeInformation -Encoding UTF8 }
    SaveJson $Meta (Join-Path $Dir 'summary.json')
}
function NewMeta($Test,[string]$Dir){
    return [ordered]@{Version=$script:Version; Device=$script:Device; RunId=$script:RunId; Role=$script:Role; ID=$Test.ID; Name=$Test.Name; Mode=$Test.Mode; Seconds=[int]$Test.Seconds; TargetPayload_bps=[long]$Test.Bitrate; UDPpayload_bytes=[int]$Test.Payload; Frame_bytes=[int]$Test.FrameBytes; Attempt=(Split-Path -Leaf $Dir); StartUTC=$null; EndUTC=$null; Status='INCOMPLETE'; Error=''; Ping=$null; Flows=@(); Peer=$null; LaunchBound_ms=$null}
}
# Scoped inbound rules. These are removed on a normal exit; never change firewall profiles.
function AddRule([string]$Protocol,[int[]]$Ports,[string[]]$Remote,[string]$Program){
    $name='SwitchResearchV2-'+[Guid]::NewGuid().ToString('N')
    New-NetFirewallRule -Name $name -DisplayName $name -Direction Inbound -Action Allow -Protocol $Protocol -LocalPort $Ports -LocalAddress $script:IP -RemoteAddress $Remote -Program $Program -Profile Any | Out-Null
    $script:Rules+= $name
}
function OpenRules {
    $principal=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if(!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'PC2/PC3: close and right-click this CMD file -> Run as administrator.'}
    AddRule 'TCP' @($script:ControlPort) @($script:Controller) (Join-Path $PSHOME 'powershell.exe')
    if($script:Role -eq 'PC2'){
        AddRule 'TCP' @(5201,5202) @($script:Controller,$script:Peer3) $script:Exe
        AddRule 'UDP' @(5201,5202) @($script:Controller,$script:Peer3) $script:Exe
        $icmpName='SwitchResearchV2-'+[Guid]::NewGuid().ToString('N')
        New-NetFirewallRule -Name $icmpName -DisplayName $icmpName -Direction Inbound -Action Allow -Protocol ICMPv4 -IcmpType 8 -LocalAddress $script:IP -RemoteAddress $script:Controller -Profile Any | Out-Null
        $script:Rules += $icmpName
    }
}
function StartServers {
    $e=Join-Path $script:RoleRoot ('server_logs\'+(Stamp)); MkDir $e
    foreach($port in @(5201,5202)){
        if(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue){ throw "Port $port is already in use. Close the old iPerf3 server windows, then restart V2." }
        $a=@('-4','-s','-B',$script:IP,'-p',[string]$port,'--forceflush')
        $p=Start-Process -FilePath $script:Exe -ArgumentList $a -NoNewWindow -PassThru -RedirectStandardOutput (Join-Path $e "server_$port.txt") -RedirectStandardError (Join-Path $e "server_${port}_stderr.txt")
        $script:Servers += $p
        Start-Sleep -Milliseconds 700
        if($p.HasExited -or !(Get-NetTCPConnection -State Listen -LocalAddress $script:IP -LocalPort $port -ErrorAction SilentlyContinue)){throw "iPerf3 server $port failed. See $e"}
        Say "Server listening on $script:IP port $port"
    }
}
# Control messages only from PC1 lab IP, matching script version and session. No arbitrary command/file access.
function RequestPeer([string]$Address,[string]$Action,[hashtable]$Extra=@{},[int]$Timeout=8000){
    $client=[Net.Sockets.TcpClient]::new([Net.IPEndPoint]::new([Net.IPAddress]::Parse($script:IP),0))
    $sent=UtcNow; $sw=[Diagnostics.Stopwatch]::StartNew()
    try{
        $ar=$client.BeginConnect($Address,$script:ControlPort,$null,$null)
        try{if(!$ar.AsyncWaitHandle.WaitOne(4000)){throw "Peer $Address not reachable on TCP $script:ControlPort."};$client.EndConnect($ar)}finally{$ar.AsyncWaitHandle.Close()}
        $client.ReceiveTimeout=$Timeout; $client.SendTimeout=$Timeout
        $stream=$client.GetStream(); $enc=[Text.UTF8Encoding]::new($false)
        $writer=[IO.StreamWriter]::new($stream,$enc,4096,$true); $writer.AutoFlush=$true
        $reader=[IO.StreamReader]::new($stream,$enc,$false,4096,$true)
        $req=@{Version=$script:Version; ScriptHash=$script:ScriptHash; Device=$script:Device; RunId=$script:RunId; Action=$Action}
        foreach($k in $Extra.Keys){$req[$k]=$Extra[$k]}
        $writer.WriteLine(($req|ConvertTo-Json -Depth 8 -Compress))
        $line=$reader.ReadLine(); if(!$line){throw "No reply from $Address."}
        $res=$line|ConvertFrom-Json; if(!$res.OK){throw "Peer $Address : $($res.Error)"}
        return [pscustomobject]@{Reply=$res; SentUTC=$sent; ReceivedUTC=(UtcNow); ElapsedMs=$sw.Elapsed.TotalMilliseconds}
    }finally{$client.Close()}
}
function GetPeerFiles([string]$Base){
    $list=[Collections.Generic.List[object]]::new(); $bytes=0L
    if(!(Test-Path $Base)){return @()}
    foreach($f in @(Get-ChildItem -LiteralPath $Base -File -Recurse)){
        if($f.Extension -notin @('.txt','.json','.csv','.log')){continue}
        if($f.Length -gt 12000000 -or $bytes+$f.Length -gt 30000000){Write-Warning "Collection limit: $($f.Name) kept locally.";continue}
        $rel=$f.FullName.Substring($Base.Length).TrimStart('\')
        $fs=$null; $mem=$null
        try{ $fs=[IO.File]::Open($f.FullName,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite); $mem=[IO.MemoryStream]::new(); $fs.CopyTo($mem); $raw=$mem.ToArray(); $bytes+=$raw.Length; $list.Add([pscustomobject]@{Name=$rel; Data=[Convert]::ToBase64String($raw)}) }
        catch{Write-Warning "File kept locally: $rel"}finally{if($fs){$fs.Dispose()};if($mem){$mem.Dispose()}}
    }
    return $list.ToArray()
}
function StorePeerFiles($Files,[string]$Dest){
    MkDir $Dest; $rootPath=[IO.Path]::GetFullPath($Dest).TrimEnd('\')+'\'
    foreach($f in @($Files)){
        if(!$f.Name -or [IO.Path]::IsPathRooted([string]$f.Name)){throw 'Invalid remote file name.'}
        $p=[IO.Path]::GetFullPath((Join-Path $Dest $f.Name))
        if(!$p.StartsWith($rootPath,[StringComparison]::OrdinalIgnoreCase)){throw 'Invalid remote file path.'}
        MkDir (Split-Path -Parent $p); [IO.File]::WriteAllBytes($p,[Convert]::FromBase64String($f.Data))
    }
}
function FinishPeer([string]$Reason=''){
    if(!$script:Active){return}
    $x=$script:Active
    if(!$Reason -and !$x.Process.HasExited -and $x.Watch.Elapsed.TotalSeconds -lt ([int]$x.Test.Seconds+40)){return}
    try{
        if($Reason){throw $Reason}
        if(!$x.Process.HasExited){throw 'Congestion client timeout.'}
        $j=ReadIperf $x.Dir $x.Process; $x.Meta.Flows=@(ParseFlows $x.Test $j); $x.Meta.Status='COMPLETE'
    }catch{$x.Meta.Status='FAILED';$x.Meta.Error=$_.Exception.Message;StopOwned $x.Process}
    $x.Meta.EndUTC=UtcNow
    SaveNicStats (Join-Path $x.Dir 'nic-after.json'); SaveResult $x.Meta $x.Dir
    Say "PC3 $($x.Test.ID): $($x.Meta.Status)"
    $script:Active=$null
}
# Optional PRTG v1 API access. Token is never written to disk or sent to PC1.
function PrtgRequest([string]$Path,[string]$OutFile=''){
    $params=@{Uri=($script:PrtgBase+$Path);Headers=@{Authorization=('Bearer '+$script:PrtgKey)};UseBasicParsing=$true;TimeoutSec=20;MaximumRedirection=0;ErrorAction='Stop'}
    if($OutFile){$params.OutFile=$OutFile;Invoke-WebRequest @params | Out-Null}else{return (Invoke-WebRequest @params).Content}
}
function ConfigurePrtg {
    Write-Host 'PRTG: confirm correct DUT, 3 traffic sensors, CPU, memory, Ping, uptime; equal polling intervals (30 or 60 s).'
    if(!(AskYes 'Are PRTG sensors ready and recording the selected DUT?')){throw 'Configure PRTG before starting PC3.'}
    if(!(AskYes 'Use optional automatic PRTG CSV export with an existing PRTG API key?')){Say 'Manual PRTG export mode. Network tests can still run.';return}
    $u=Read-Host 'PRTG local URL [http://127.0.0.1]'
    if($u){ if($u -notmatch '^https?://(127\.0\.0\.1|localhost)(:\d{1,5})?/?$'){Write-Warning 'Only local PRTG URL allowed; manual export.';return};$script:PrtgBase=$u.TrimEnd('/') }
    $secure=Read-Host 'Enter PRTG API key (hidden, read-only access recommended)' -AsSecureString
    $ptr=[Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try{$script:PrtgKey=[Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)}finally{[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)}
    try{
        $j=(PrtgRequest '/api/table.json?content=sensors&columns=objid,device,sensor,status&count=5000')|ConvertFrom-Json
        $all=@($j.sensors); if(!$all.Count -or !$all[0].objid){throw 'Sensor inventory unavailable.'}
        $all|Select-Object objid,device,sensor,status|Format-Table -AutoSize|Out-Host
        $ids=Read-Host 'Enter comma-separated sensor IDs for THIS DUT (e.g. 2001,2002,2003); blank = manual'
        if(!$ids){$script:PrtgKey=$null;return}
        $wanted=@($ids -split '[,; ]+' | Where-Object {$_} | Select-Object -Unique)
        if($wanted.Count -gt 20 -or @($wanted|Where-Object {$_ -notmatch '^\d+$'}).Count){throw 'Invalid sensor IDs.'}
        $script:PrtgSensors=@($all|Where-Object {[string]$_.objid -in $wanted})
        if($script:PrtgSensors.Count -ne $wanted.Count){throw 'One or more sensor IDs were not found.'}
        $script:PrtgSensors|Select-Object objid,device,sensor,status|Format-Table -AutoSize|Out-Host
        if(!(AskYes 'Confirm these sensor IDs correspond to the selected DUT and current port mapping')){throw 'Sensor selection not confirmed.'}
        $script:PrtgSensors|Select-Object objid,device,sensor,status|Export-Csv -LiteralPath (Join-Path $script:RoleRoot 'PRTG\selected-sensors.csv') -NoTypeInformation -Encoding UTF8
        Say 'PRTG automatic export configured. API key is memory-only.'
    }catch{$script:PrtgKey=$null;$script:PrtgSensors=@();Write-Warning 'PRTG API setup failed or was cancelled. Use manual Historic Data export; measurements can continue.'}
}
function ExportPrtg([string]$Start,[string]$End){
    $s=[DateTimeOffset]::Parse($Start);$e=[DateTimeOffset]::Parse($End)
    if($e -le $s -or ($e-$s).TotalHours -gt 24){throw 'Invalid PRTG time range.'}
    $dir=Join-Path $script:RoleRoot ('PRTG\export_'+(Stamp)); MkDir $dir
    $window=[ordered]@{StartUTC=$s.ToUniversalTime().ToString('o');EndUTC=$e.ToUniversalTime().ToString('o');StartLocal=$s.ToLocalTime().ToString('o');EndLocal=$e.ToLocalTime().ToString('o');PC3TimeZone=[TimeZoneInfo]::Local.Id;Avg=0;TimeNote='Verify that PRTG server/account timezone equals PC3 local time; inspect coverage.'}
    SaveJson $window (Join-Path $dir 'window.json')
    if(!$script:PrtgKey -or !$script:PrtgSensors.Count){
        Write-Warning "Manual PRTG CSV export: $($window.StartLocal) to $($window.EndLocal). Save under $dir"
        return [pscustomobject]@{Status='MANUAL_REQUIRED';Directory=$dir;Window=$window}
    }
    $ss=$s.ToLocalTime().ToString('yyyy-MM-dd-HH-mm-ss');$ee=$e.ToLocalTime().ToString('yyyy-MM-dd-HH-mm-ss')
    $report=@();$n=0
    foreach($sensor in $script:PrtgSensors){
        if($n -gt 0){Start-Sleep -Seconds 13};$n++
        $id=[int]$sensor.objid; $name=([string]$sensor.sensor -replace '[^a-zA-Z0-9_-]','_'); if($name.Length -gt 70){$name=$name.Substring(0,70)}
        $f=Join-Path $dir ("${id}_${name}.csv"); $status='SAVED'
        try{ PrtgRequest "/api/historicdata.csv?id=$id&avg=0&sdate=$ss&edate=$ee" $f
            $lines=@(Get-Content -LiteralPath $f -TotalCount 2)
            if($lines.Count -lt 2 -or $lines[0] -match '^\s*<'){throw 'No CSV data or error page.'}
        }catch{$status='CHECK_MANUALLY';Write-Warning "PRTG sensor $id export failed or empty.";if(Test-Path $f){Move-Item -LiteralPath $f -Destination ($f+'.invalid.txt')}}
        $report += [pscustomobject]@{ID=$id;Sensor=$sensor.sensor;Status=$status;File=(Split-Path -Leaf $f)}
        Say "PRTG sensor $id : $status"
    }
    $report|Export-Csv -LiteralPath (Join-Path $dir 'export-status.csv') -NoTypeInformation -Encoding UTF8
    $final=if(@($report|Where-Object Status -ne 'SAVED').Count){'PARTIAL_CHECK'}else{'SAVED_CHECK_COVERAGE'}
    return [pscustomobject]@{Status=$final;Directory=$dir;Window=$window;Sensors=$report}
}
function HandleRequest($q){
    if($q.Version -ne $script:Version -or $q.ScriptHash -ne $script:ScriptHash -or $q.Device -ne $script:Device -or $q.RunId -ne $script:RunId){throw 'Wrong script version/hash, DUT or Run ID. Restart peer with matching selection.'}
    switch([string]$q.Action){
        'hello' {
            $lab=GetLabAdapter
            if($script:Role -eq 'PC2'){
                if($script:Servers.Count -ne 2 -or @($script:Servers|Where-Object HasExited).Count){throw 'PC2 servers not both running.'}
            }
            return @{OK=$true;Role=$script:Role;UTC=(UtcNow);Environment=$script:Environment;Lab=$lab;PrtgAutomatic=([bool]$script:PrtgKey);Busy=([bool]$script:Active)}
        }
        'start' {
            if($script:Role -ne 'PC3' -or $q.ID -notin @('T14','T15')){throw 'Only PC3 congestion tests can be started.'}
            if($script:Active){throw 'PC3 is busy with a previous test.'}
            $null=GetLabAdapter; $t=GetTest $q.ID; $dir=NewAttempt $t; $meta=NewMeta $t $dir
            SaveNicStats (Join-Path $dir 'nic-before.json'); $meta.StartUTC=UtcNow; SaveJson $meta (Join-Path $dir 'planned.json')
            try{ $p=StartIperf $t $dir 5202; $script:Active=[pscustomobject]@{Test=$t;Dir=$dir;Meta=$meta;Process=$p;Watch=[Diagnostics.Stopwatch]::StartNew()} }
            catch{$meta.EndUTC=UtcNow;$meta.Status='FAILED';$meta.Error=$_.Exception.Message;SaveResult $meta $dir;throw}
            return @{OK=$true;Attempt=$meta.Attempt;ID=$t.ID;StartUTC=$meta.StartUTC}
        }
        'status' {
            if($script:Role -ne 'PC3' -or $q.ID -notin @('T14','T15') -or $q.Attempt -notmatch '^A\d{2,3}$'){throw 'Invalid status request.'}
            $t=GetTest $q.ID; $dir=Join-Path (TestFolder $t) $q.Attempt; $file=Join-Path $dir 'summary.json'
            if(Test-Path $file){return @{OK=$true;Done=$true;Summary=(ReadJson $file);Files=@(GetPeerFiles $dir)}}
            if($script:Active -and $script:Active.Dir -eq $dir){return @{OK=$true;Done=$false}}
            throw 'Requested PC3 attempt is not active and has no summary.'
        }
        'cancel' {
            if($script:Role -eq 'PC3' -and $script:Active -and $script:Active.Test.ID -eq $q.ID -and $script:Active.Meta.Attempt -eq $q.Attempt){ FinishPeer 'Cancelled because PC1 test failed.' }
            return @{OK=$true}
        }
        'export' {
            if($script:Role -ne 'PC3' -or $script:Active){throw 'PRTG export requires idle PC3.'}
            return @{OK=$true;Export=(ExportPrtg $q.StartUTC $q.EndUTC)}
        }
        'collect' {
            if($script:Active){throw 'Collection requires idle peer.'}
            return @{OK=$true;Role=$script:Role;Files=@(GetPeerFiles $script:RoleRoot)}
        }
        default {throw 'Unknown control action.'}
    }
}
function AgentLoop {
    OpenRules
    if($script:Role -eq 'PC2'){StartServers}
    if($script:Role -eq 'PC3'){ConfigurePrtg}
    $listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Parse($script:IP),$script:ControlPort)
    try{
        $listener.Start(); Say "$script:Role READY | $script:Device $script:RunId | Keep this window open. Q = stop agent."
        Write-Host "Results: $script:RoleRoot"
        while($true){
            FinishPeer
            if([Console]::KeyAvailable){ $key=[Console]::ReadKey($true); if($key.Key -eq [ConsoleKey]::Q){if($script:Active){Write-Warning 'Test active. Wait until it finishes.'}else{break}} }
            if(!$listener.Pending()){Start-Sleep -Milliseconds 100;continue}
            $c=$listener.AcceptTcpClient()
            try{
                if($c.Client.RemoteEndPoint.Address.ToString() -ne $script:Controller){continue}
                $c.ReceiveTimeout=5000;$c.SendTimeout=60000
                $st=$c.GetStream();$enc=[Text.UTF8Encoding]::new($false)
                $rd=[IO.StreamReader]::new($st,$enc,$false,4096,$true);$wr=[IO.StreamWriter]::new($st,$enc,4096,$true);$wr.AutoFlush=$true
                try{
                    $line=$rd.ReadLine();if(!$line -or $line.Length -gt 8192){throw 'Invalid request.'}
                    $q=$line|ConvertFrom-Json; $reply=HandleRequest $q
                }catch{$reply=@{OK=$false;Error=$_.Exception.Message}}
                $wr.WriteLine(($reply|ConvertTo-Json -Depth 40 -Compress))
            }catch{Write-Warning "Control connection failed: $($_.Exception.Message)"}finally{$c.Close()}
        }
    }finally{$listener.Stop();if($script:Active){FinishPeer 'Agent stopped.'}}
}
# PC1 controller. No load starts until matching PC2 and PC3 agents respond.
function FreezeSession {
    $path=Join-Path $script:RoleRoot 'session.json'
    $identity=[ordered]@{Version=$script:Version;ScriptSHA256=$script:ScriptHash;BinarySignature=$script:BinarySignature;Device=$script:Device;RunId=$script:RunId;Role=$script:Role;IP=$script:IP;MAC=$script:Lab.MAC;MTU=$script:Lab.MTU;Speed=$script:Lab.Speed}
    if(Test-Path $path){
        $old=ReadJson $path
        foreach($k in $identity.Keys){if([string]$old.$k -ne [string]$identity[$k]){throw "Session identity changed ($k). Use a new Run ID, not mixed data."}}
    }else{SaveJson $identity $path}
}
function CheckPeers {
    $script:Lab=GetLabAdapter
    if($script:Lab.Role -ne 'PC1'){throw 'Controller must be PC1.'}
    $sourceRoute=@(Find-NetRoute -RemoteIPAddress $script:Target | Where-Object { $_.IPAddress })
    if($sourceRoute.Count -ne 1 -or $sourceRoute[0].IPAddress -ne $script:IP){throw 'Windows route to PC2 does not use the lab IP.'}
    if(!(PingOnce $script:Mgmt)){throw 'Selected DUT management IP is unreachable.'}
    $list=@()
    foreach($peer in @(@{IP=$script:Target;Role='PC2'},@{IP=$script:Peer3;Role='PC3'})){
        $a=RequestPeer $peer.IP 'hello'
        $r=$a.Reply
        if($r.Role -ne $peer.Role -or $r.Lab.IP -ne $peer.IP -or $r.Busy){throw "Unexpected role/IP or busy peer $($peer.IP)."}
        if($r.Environment.BinarySignature -ne $script:BinarySignature){throw "iPerf3 EXE/DLL hashes differ on $($peer.Role). Use the same build on all 3 PCs."}
        $t1=[DateTimeOffset]::Parse($a.SentUTC);$t2=[DateTimeOffset]::Parse($a.ReceivedUTC);$remote=[DateTimeOffset]::Parse($r.UTC)
        $mid=$t1.AddMilliseconds(($t2-$t1).TotalMilliseconds/2)
        $offset=($remote-$mid).TotalMilliseconds
        $list += [pscustomobject]@{Role=$peer.Role;IP=$peer.IP;ClockOffsetEstimate_ms=$offset;ControlRoundTrip_ms=$a.ElapsedMs;PeerUTC=$r.UTC;PC1SentUTC=$a.SentUTC;PC1ReceivedUTC=$a.ReceivedUTC;Environment=$r.Environment;Lab=$r.Lab;PrtgAutomatic=$r.PrtgAutomatic}
        if([Math]::Abs($offset) -gt 2000){Write-Warning "$($peer.Role) clock differs by approximately $([Math]::Round($offset)) ms. Timestamps will be preserved; verify time alignment."}
        Say "$($peer.Role) READY | same DUT, run, script and iPerf3 build"
    }
    $script:Peers=$list
    $file=Join-Path $script:RoleRoot ('environment\peer-check_'+(Stamp)+'.json')
    SaveJson $list $file
    return $list
}
function Rest([int]$Seconds=$script:Rest){
    Say "Rest $Seconds seconds (no deliberate iPerf load)."
    Start-Sleep -Seconds $Seconds
}
function SmokeTest {
    $null=CheckPeers
    if(!(PingOnce $script:Target)){throw 'PC2 does not answer ICMP. Confirm PC2 agent/firewall and IP.'}
    $routeSource=@(Find-NetRoute -RemoteIPAddress $script:Target | Where-Object { $_.IPAddress })
    if($routeSource.Count -ne 1 -or $routeSource[0].IPAddress -ne $script:IP){throw 'Windows route to PC2 does not use the lab IP. Check duplicate routes/interfaces.'}
    $dir=Join-Path $script:RoleRoot ('preflight\'+(Stamp));MkDir $dir
    # Short checks are NOT scientific results. Repeat the same checks on both DUTs.
    foreach($id in @('T02','T03','T04','T09','T12')){
        $t=GetTest $id;$d=Join-Path $dir $id;MkDir $d;$p=$null
        try{
            Say "Preflight $id (3 s)"
            $p=StartIperf $t $d 5201 3
            if(!$p.WaitForExit(25000)){throw "Preflight $id timeout."}
            $j=ReadIperf $d $p
            $flows=@(ParseFlows $t $j);SaveJson $flows (Join-Path $d 'flows.json')
        }catch{
            $_.Exception.Message|Set-Content -LiteralPath (Join-Path $d 'error.txt') -Encoding UTF8
            if($id -in @('T02','T04')){throw}
            Write-Warning "Optional preflight $id failed; its scientific attempt will be logged separately."
        }finally{StopOwned $p}
    }
    'PASSED'|Set-Content -LiteralPath (Join-Path $dir 'status.txt') -Encoding UTF8
    Rest 60
    Say 'Preflight passed. Scientific tests may now start.'
}
function EnsurePreflight {
    $base=Join-Path $script:RoleRoot 'preflight'
    $ok=$false
    if(Test-Path $base){foreach($f in @(Get-ChildItem -LiteralPath $base -Filter status.txt -File -Recurse)){if((Get-Content -LiteralPath $f.FullName -Raw).Trim() -eq 'PASSED'){$ok=$true;break}}}
    if(!$ok){SmokeTest}else{$null=CheckPeers}
}
function WaitPeerResult($Test,$Ack,[string]$Dir){
    $end=[Diagnostics.Stopwatch]::StartNew()
    while($end.Elapsed.TotalSeconds -lt 55){
        $r=RequestPeer $script:Peer3 'status' @{ID=$Test.ID;Attempt=$Ack.Reply.Attempt} 20000
        if($r.Reply.Done){
            $peerDir=Join-Path $Dir 'PC3_peer'; StorePeerFiles $r.Reply.Files $peerDir
            return $r.Reply.Summary
        }
        Start-Sleep -Milliseconds 800
    }
    throw 'PC3 congestion result did not arrive. Original PC3 files are retained.'
}
function RunOne($Test){
    $null=CheckPeers
    $dir=NewAttempt $Test; $meta=NewMeta $Test $dir
    $proc=$null;$ack=$null;$watch=[Diagnostics.Stopwatch]::new();$pingData=$null
    SaveNicStats (Join-Path $dir 'nic-before.json')
    SaveJson $meta (Join-Path $dir 'planned.json')
    Say "$script:Device $script:RunId $($Test.ID) $($Test.Name) | $($Test.Seconds) seconds | $dir"
    try{
        if($Test.Mode -eq 'congestion'){
            $ack=RequestPeer $script:Peer3 'start' @{ID=$Test.ID} 12000
            SaveJson $ack (Join-Path $dir 'pc3-start-ack.json')
        }
        $meta.StartUTC=UtcNow
        if($Test.Mode -ne 'idle'){
            $proc=StartIperf $Test $dir 5201
        }else{'ICMP only; PRTG monitoring remains active.'|Set-Content -LiteralPath (Join-Path $dir 'command.txt') -Encoding UTF8}
        $watch.Start()
        if($ack){$meta.LaunchBound_ms=([DateTimeOffset]::UtcNow-[DateTimeOffset]::Parse($ack.SentUTC)).TotalMilliseconds}
        $meta.Status='RUNNING';SaveJson $meta (Join-Path $dir 'planned.json')
        $pingData=PingSeries ([int]$Test.Seconds) $dir $proc
        $meta.Ping=$pingData
        if($proc){
            if(!$proc.WaitForExit(40000)){throw 'iPerf3 did not finish in the allowed time.'}
            $j=ReadIperf $dir $proc;$meta.Flows=@(ParseFlows $Test $j)
        }
        $meta.EndUTC=UtcNow
        if($ack){
            $peer=WaitPeerResult $Test $ack $dir;$meta.Peer=$peer
            if($peer.Status -ne 'COMPLETE'){throw "PC3 congestion client failed: $($peer.Error)"}
            $meta.Flows+=@($peer.Flows)
        }
        if(!$pingData.Sent -or $pingData.MissingSamples -gt 0){throw "ICMP schedule incomplete: $($pingData.MissingSamples) samples missing. Preserve and repeat."}
        if($ack -and $meta.LaunchBound_ms -gt 5000){throw 'Congestion launch-time upper bound exceeded 5 seconds. Repeat; inspect peer timing.'}
        # Rate deviation is evidence, not silently adjusted or discarded. Check actual receiver/sender rates during analysis.
        $meta.Status='COMPLETE'
    }catch{
        $meta.Status='FAILED';$meta.Error=$_.Exception.Message;Write-Warning $meta.Error
        if($ack){try{$null=RequestPeer $script:Peer3 'cancel' @{ID=$Test.ID;Attempt=$ack.Reply.Attempt}}catch{Write-Warning 'PC3 cancel could not be confirmed; check its window.'}}
    }finally{
        StopOwned $proc
        if(!$meta.EndUTC){$meta.EndUTC=UtcNow}
        SaveNicStats (Join-Path $dir 'nic-after.json')
        SaveResult $meta $dir
        $watch.Stop()
    }
    if($meta.Status -ne 'COMPLETE'){Write-Warning "Test $($Test.ID) failed. Evidence retained: $dir. Resume ALL retries only missing tests.";return $false}
    if($meta.Flows.Count){$meta.Flows|Select-Object Direction,Sender_bps,Receiver_bps,Jitter_ms,UDP_loss_pct|Format-Table -AutoSize|Out-Host}
    Write-Host "COMPLETE $($Test.ID) | RTT mean=$($meta.Ping.Mean_ms) ms | ICMP loss=$($meta.Ping.Loss_pct)%" -ForegroundColor Green
    return $true
}
function LatestComplete([string]$Base,$Test){
    $folder=Join-Path $Base ($Test.ID+'_'+$Test.Name)
    if(!(Test-Path $folder)){return $null}
    foreach($a in @(Get-ChildItem -LiteralPath $folder -Directory | Where-Object Name -match '^A\d{2,3}$' | Sort-Object { [int]$_.Name.Substring(1) } -Descending)){
        $file=Join-Path $a.FullName 'summary.json'
        if(Test-Path $file){try{$r=ReadJson $file;if($r.Status -eq 'COMPLETE' -and $r.Role -eq 'PC1' -and $r.ID -eq $Test.ID){return $r}}catch{}}
    }
    return $null
}
function MetricsFor([string]$Dut,[string]$Run){
    $base=Join-Path $script:Root "results\$Dut\$Run\PC1"
    foreach($t in $script:Plan){
        $r=LatestComplete $base $t
        if(!$r){continue}
        $fset=@($r.Flows)
        if($t.Mode -eq 'idle'){$fset=@([pscustomobject]@{Direction='ICMP_only'})}
        foreach($f in $fset){
            # RTT is always the PC1-to-PC2 ICMP round trip, not individual UDP flow latency.
            [pscustomobject][ordered]@{Device=$Dut;RunId=$Run;ID=$t.ID;Name=$t.Name;Attempt=$r.Attempt;Direction=$f.Direction;StartUTC=$r.StartUTC;EndUTC=$r.EndUTC;Duration_s=$r.Seconds;TargetPayload_Mbps=if($null -ne $f.TargetPayload_bps){$f.TargetPayload_bps/1000000.0}else{$null};Frame_bytes=$f.NominalFrame_bytes;Sender_Mbps=if($null -ne $f.Sender_bps){$f.Sender_bps/1000000.0}else{$null};Receiver_Mbps=if($null -ne $f.Receiver_bps){$f.Receiver_bps/1000000.0}else{$null};Jitter_ms=$f.Jitter_ms;UDP_loss_pct=$f.UDP_loss_pct;UDP_lost_packets=$f.UDP_lost_packets;UDP_reported_packets=$f.UDP_reported_packets;EstimatedRxDatagramsPerSec=$f.EstimatedRxDatagramsPerSec;EstimatedSenderWire_Mbps=if($null -ne $f.EstimatedSenderWire_bps){$f.EstimatedSenderWire_bps/1000000.0}else{$null};TCP_retransmits=$f.TCP_retransmits;PC1_PC2_RTT_Mean_ms=$r.Ping.Mean_ms;PC1_PC2_RTT_P95_ms=$r.Ping.P95_ms;PC1_PC2_RTT_Min_ms=$r.Ping.Min_ms;PC1_PC2_RTT_Max_ms=$r.Ping.Max_ms;PC1_PC2_RTT_SD_ms=$r.Ping.SD_ms;ICMP_loss_pct=$r.Ping.Loss_pct;ICMP_sent=$r.Ping.Sent;ICMP_received=$r.Ping.Received;CongestionLaunchBound_ms=$r.LaunchBound_ms}
        }
    }
}
function MakeReports {
    $dir=Join-Path $script:Root ('reports\'+$script:RunId+'_'+(Stamp));MkDir $dir
    $o=@(MetricsFor 'OVS' $script:RunId);$c=@(MetricsFor 'Cisco' $script:RunId)
    if($o.Count){$o|Export-Csv -LiteralPath (Join-Path $dir 'OVS_metrics.csv') -NoTypeInformation -Encoding UTF8}
    if($c.Count){$c|Export-Csv -LiteralPath (Join-Path $dir 'Cisco_metrics.csv') -NoTypeInformation -Encoding UTF8}
    $all=@($o)+@($c);if($all.Count){$all|Export-Csv -LiteralPath (Join-Path $dir 'all_metrics.csv') -NoTypeInformation -Encoding UTF8}
    $coverage=foreach($t in $script:Plan){[pscustomobject]@{ID=$t.ID;Test=$t.Name;OVS=if(@($o|Where-Object ID -eq $t.ID).Count){'COMPLETE'}else{'MISSING'};Cisco=if(@($c|Where-Object ID -eq $t.ID).Count){'COMPLETE'}else{'MISSING'}}}
    $coverage|Export-Csv -LiteralPath (Join-Path $dir 'coverage.csv') -NoTypeInformation -Encoding UTF8
    $aPath=Join-Path $script:Root "results\OVS\$script:RunId\PC1\session.json";$bPath=Join-Path $script:Root "results\Cisco\$script:RunId\PC1\session.json"
    if((Test-Path $aPath) -and (Test-Path $bPath)){
        $a=ReadJson $aPath;$b=ReadJson $bPath
        $mismatch=@(foreach($field in @('ScriptSHA256','BinarySignature','MAC','MTU','Speed','IP')){if([string]$a.$field -ne [string]$b.$field){$field}})
        if($mismatch.Count){Write-Warning ('No paired report: PC1 session differs: '+($mismatch -join ', '));return $dir}
    }
    if($o.Count -and $c.Count){
        $envPairs=@{}
        foreach($dut in @('OVS','Cisco')){
            $pbase=Join-Path $script:Root "results\$dut\$script:RunId\PC1\environment"
            $pf=Get-ChildItem -LiteralPath $pbase -Filter 'peer-check_*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
            if(!$pf){Write-Warning "No paired report: missing peer verification for $dut.";return $dir}
            $envPairs[$dut]=@(ReadJson $pf.FullName)
        }
        foreach($role in @('PC2','PC3')){
            $aa=@($envPairs['OVS']|Where-Object Role -eq $role);$bb=@($envPairs['Cisco']|Where-Object Role -eq $role)
            if($aa.Count -ne 1 -or $bb.Count -ne 1){Write-Warning "Missing $role verification.";return $dir}
            foreach($field in @('IP','MAC','MTU','Speed')){if([string]$aa[0].Lab.$field -ne [string]$bb[0].Lab.$field){Write-Warning "No paired report: $role $field differs.";return $dir}}
            if($aa[0].Environment.BinarySignature -ne $bb[0].Environment.BinarySignature){Write-Warning "No paired report: $role iPerf3 differs.";return $dir}
        }
    }
    $paired=foreach($x in $o){
        $y=@($c|Where-Object { $_.ID -eq $x.ID -and $_.Direction -eq $x.Direction })
        if($y.Count -ne 1){continue};$y=$y[0]
        [pscustomobject][ordered]@{ID=$x.ID;Test=$x.Name;Direction=$x.Direction;OVS_attempt=$x.Attempt;Cisco_attempt=$y.Attempt;OVS_goodput_Mbps=$x.Receiver_Mbps;Cisco_goodput_Mbps=$y.Receiver_Mbps;OVS_sender_Mbps=$x.Sender_Mbps;Cisco_sender_Mbps=$y.Sender_Mbps;OVS_jitter_ms=$x.Jitter_ms;Cisco_jitter_ms=$y.Jitter_ms;OVS_UDP_loss_pct=$x.UDP_loss_pct;Cisco_UDP_loss_pct=$y.UDP_loss_pct;OVS_PC1_PC2_RTT_mean_ms=$x.PC1_PC2_RTT_Mean_ms;Cisco_PC1_PC2_RTT_mean_ms=$y.PC1_PC2_RTT_Mean_ms;OVS_PC1_PC2_RTT_p95_ms=$x.PC1_PC2_RTT_P95_ms;Cisco_PC1_PC2_RTT_p95_ms=$y.PC1_PC2_RTT_P95_ms;OVS_ICMP_loss_pct=$x.ICMP_loss_pct;Cisco_ICMP_loss_pct=$y.ICMP_loss_pct;OVS_estimated_rx_fps=$x.EstimatedRxDatagramsPerSec;Cisco_estimated_rx_fps=$y.EstimatedRxDatagramsPerSec}
    }
    if(@($paired).Count){$paired|Export-Csv -LiteralPath (Join-Path $dir 'paired-comparison.csv') -NoTypeInformation -Encoding UTF8}
    'Compare only matched test IDs/directions. Verify peer environments, actual offered rates, switch-side duplex, sensor coverage and timestamps. Empty cells mean not applicable/unavailable.'|Set-Content -LiteralPath (Join-Path $dir 'READ_FIRST.txt') -Encoding UTF8
    Say "Reports: $dir"
    return $dir
}
function CollectAll([switch]$Export){
    $dir=Join-Path $script:RunRoot ('collected\'+(Stamp));MkDir $dir
    $mf=Join-Path $script:RoleRoot 'manifest.csv'
    try{if($Export -and (Test-Path $mf)){
        $rows=@(Import-Csv -LiteralPath $mf|Where-Object {$_.StartUTC -and $_.EndUTC})
        if($rows.Count){
            $start=($rows|ForEach-Object {[DateTimeOffset]::Parse($_.StartUTC)}|Sort-Object|Select-Object -First 1)
            $end=($rows|ForEach-Object {[DateTimeOffset]::Parse($_.EndUTC)}|Sort-Object|Select-Object -Last 1)
            # The peer's local clock may differ; preserve both the original interval and corrected request.
            $pc3=RequestPeer $script:Peer3 'hello';$m1=[DateTimeOffset]::Parse($pc3.SentUTC);$m2=[DateTimeOffset]::Parse($pc3.ReceivedUTC);$mid=$m1.AddMilliseconds(($m2-$m1).TotalMilliseconds/2)
            $off=([DateTimeOffset]::Parse($pc3.Reply.UTC)-$mid).TotalMilliseconds
            $w=[ordered]@{PC1StartUTC=$start.ToString('o');PC1EndUTC=$end.ToString('o');PC3OffsetEstimate_ms=$off;ControlRTT_ms=$pc3.ElapsedMs;PC3RequestedStartUTC=$start.AddMilliseconds($off).ToString('o');PC3RequestedEndUTC=$end.AddMilliseconds($off).ToString('o')}
            SaveJson $w (Join-Path $dir 'prtg-request-window.json')
            try{
                # Allow one 60-second scan interval after the final measurement, if needed.
                $remain=60-([DateTimeOffset]::UtcNow-$end).TotalSeconds
                if($remain -gt 0){Say 'Allowing final PRTG scan to be recorded.';Start-Sleep -Seconds ([int][Math]::Ceiling($remain))}
                Say 'Requesting PRTG raw export on PC3 (optional API; otherwise manual window).'
                $resp=RequestPeer $script:Peer3 'export' @{StartUTC=$w.PC3RequestedStartUTC;EndUTC=$w.PC3RequestedEndUTC} 700000
                SaveJson $resp.Reply.Export (Join-Path $dir 'prtg-export-status.json');Say "PRTG: $($resp.Reply.Export.Status)"
            }catch{Write-Warning "PRTG export not confirmed: $($_.Exception.Message). Raw network results preserved."}
        }
    }}catch{Write-Warning "PRTG time range/export preparation failed: $($_.Exception.Message). Local data retained."}
    foreach($peer in @(@{IP=$script:Target;Role='PC2'},@{IP=$script:Peer3;Role='PC3'})){
        try{$a=RequestPeer $peer.IP 'collect' @{} 90000;StorePeerFiles $a.Reply.Files (Join-Path $dir $peer.Role);Say "Collected $($peer.Role) files."}
        catch{Write-Warning "Could not collect $($peer.Role): $($_.Exception.Message). Original files remain on that PC."}
    }
    $rp=MakeReports
    Say "All collected files: $dir"
    Say "Report folder: $rp"
}
function RunAll {
    EnsurePreflight
    $todo=@($script:Plan|Where-Object {!(HasComplete $_)})
    if(!$todo.Count){Say 'All 16 tests already have COMPLETE results. Use Collect or R02 for a separate repeat.';return}
    Write-Host "Pending tests: $($todo.ID -join ', ')"
    if(!(AskYes 'Start/resume the scientific series (up to about 120 min per DUT plus overhead)')){return}
    $failed=@()
    if(Test-Path (Join-Path $script:RoleRoot 'manifest.csv')){Rest}
    for($i=0;$i -lt $todo.Count;$i++){
        if($i -gt 0){Rest}
        if(!(RunOne $todo[$i])){$failed+=$todo[$i].ID}
    }
    if($failed.Count){Write-Warning ('Series finished with incomplete tests: '+($failed -join ', ')+'. Resume after correcting the cause.')}
    else{Say "All 16 tests complete for $script:Device $script:RunId."}
    CollectAll -Export
}
function ShowPlan {
    $script:Plan|Select-Object ID,Name,Mode,Seconds,Bitrate,Payload,FrameBytes|Format-Table -AutoSize|Out-Host
    foreach($t in $script:Plan){if($t.Mode -ne 'idle'){Write-Host "$($t.ID): iperf3 $((IperfArgs $t 5201) -join ' ')"}}
    Say 'Dry run only. No traffic generated.'
}
function ControllerMenu {
    while($true){
        $complete=@($script:Plan|Where-Object {HasComplete $_}).Count
        Write-Host "`nPC1 CONTROLLER | $script:Device $script:RunId | $complete / 16 COMPLETE" -ForegroundColor Green
        Write-Host '1. Preflight (PC2/PC3 readiness + short checks)'
        Write-Host '2. Show plan (no traffic)'
        Write-Host '3. T01 Idle only'
        Write-Host '4. Run ALL / resume remaining tests automatically (T01-T16)'
        Write-Host '5. Run one test ID (T01-T16)'
        Write-Host '6. Collect PC2/PC3 + export PRTG + build comparison CSV'
        Write-Host '7. Collect files only + build comparison CSV (after manual PRTG export)'
        Write-Host '8. Open results folder'
        Write-Host '9. Rebuild comparison CSV from local data'
        Write-Host '0. Exit / change DUT (reopen same file)'
        $pick=Read-Host 'Select'
        try{
            switch($pick){
                '1'{SmokeTest}
                '2'{ShowPlan}
                '3'{EnsurePreflight;$t=GetTest 'T01';if(!(HasComplete $t)){if(Test-Path (Join-Path $script:RoleRoot 'manifest.csv')){Rest};$null=RunOne $t}else{Say 'T01 already COMPLETE. Use a new run ID for an independent repeat.'}}
                '4'{RunAll}
                '5'{ $id=(Read-Host 'Test ID').ToUpperInvariant();$t=GetTest $id;if(HasComplete $t){Say 'Already COMPLETE. Use R02 for an independent repeat.'}else{EnsurePreflight;Rest;$null=RunOne $t} }
                '6'{CollectAll -Export}
                '7'{CollectAll}
                '8'{Start-Process explorer.exe -ArgumentList ('"'+$script:RunRoot+'"')}
                '9'{$dir=MakeReports;Start-Process explorer.exe -ArgumentList ('"'+$dir+'"')}
                '0'{return}
                default{Write-Warning 'Choose a listed menu number.'}
            }
        }catch{Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red;Write-Host 'No completed raw result is overwritten. Fix the reported issue and resume.'}
    }
}
# Main entry. The exact source is saved locally and in appendix for reproducibility.
try{
    ConfirmPlan
    InstallLocal
    $script:Lab=GetLabAdapter
    LocateIperf
    SelectSession
    FreezeSession
    SaveEnvironment
    Say "Local launcher: $(Join-Path $script:Root 'START_SwitchResearch_V2.cmd')"
    Say "Session folder: $script:RoleRoot"
    if($script:Role -eq 'PC1'){ControllerMenu}else{AgentLoop}
}catch{
    $script:Fatal=$true
    Write-Host "STOP: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host 'No previous raw result is overwritten. Correct the stated condition and reopen V2.'
}finally{
    if($script:Active){try{FinishPeer 'Session closing.'}catch{StopOwned $script:Active.Process}}
    foreach($p in $script:Servers){StopOwned $p}
    foreach($name in $script:Rules){Remove-NetFirewallRule -Name $name -ErrorAction SilentlyContinue}
    $script:PrtgKey=$null
    Write-Host 'Session closed. Local data retained.'
}

if($script:Fatal){exit 1}
