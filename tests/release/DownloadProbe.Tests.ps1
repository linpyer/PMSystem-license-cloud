Import-Module (Join-Path $PSScriptRoot '../../scripts/release/DDREC.Release.psm1') -Force
if(-not ('ProbeHandler' -as [type])) {
Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Threading;
using System.Threading.Tasks;
public class ProbeStream : MemoryStream {
 public int Delay;
 public ProbeStream(int size,int delay):base(new byte[size]){Delay=delay;}
 public override async Task<int> ReadAsync(byte[] b,int o,int c,CancellationToken t){await Task.Delay(Delay,t); return await base.ReadAsync(b,o,c,t);}
}
public class ProbeHandler : HttpMessageHandler {
 public string Mode="ok"; public int Calls; public long Length=168693226; public int Delay;
 protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage r,CancellationToken t){
 Calls++;
 if(Mode=="headers" || Mode=="slow") await Task.Delay(Delay,t);
 if(Mode=="retry" && Calls==1) return new HttpResponseMessage(HttpStatusCode.ServiceUnavailable);
 bool head=r.Method==HttpMethod.Head;
 var response=new HttpResponseMessage(head || Mode=="ignored" ? HttpStatusCode.OK : HttpStatusCode.PartialContent);
 int count=(int)Math.Min(1024,Length);
 response.Content=new StreamContent(new ProbeStream(head?0:count,Mode=="body"?Delay:0));
 response.Content.Headers.ContentLength=head?(Mode=="length"?Length+1:Length):count;
 response.Headers.AcceptRanges.Add("bytes");
 if(!head) response.Content.Headers.ContentRange=new ContentRangeHeaderValue(Mode=="range"?1:0,count-1,Length);
 return response;
 }
}
"@
}
function Invoke-ProbeFixture {
 param([string]$Mode='ok',[long]$Length=168693226,[int]$Delay=0,[int]$HeaderTimeout=2,[int]$BodyTimeout=2,[int]$Attempts=1)
 $handler=[ProbeHandler]::new();$handler.Mode=$Mode;$handler.Length=$Length;$handler.Delay=$Delay
 $client=[Net.Http.HttpClient]::new($handler);$client.Timeout=[Threading.Timeout]::InfiniteTimeSpan
 try {Test-DDRECDownloadUrl -Url 'http://fixture/installer.exe' -ExpectedLength $Length -TimeoutSeconds $HeaderTimeout -TransferTimeoutSeconds $BodyTimeout -Attempts $Attempts -Client $client}finally{$client.Dispose();$script:lastCalls=$handler.Calls}
}
Describe 'Bounded public installer validation' {
 It 'checks small file HEAD and exact Range' {(Invoke-ProbeFixture -Length 12).RangeStatusCode | Should Be 206}
 It 'checks greater than 160MB without allocating the installer' {(Invoke-ProbeFixture).ContentLength | Should Be 168693226}
 It 'allows response slower than former 20 second limit' {(Invoke-ProbeFixture -Mode slow -Delay 21000 -HeaderTimeout 30).StatusCode | Should Be 200}
 It 'classifies response header timeout' {try{Invoke-ProbeFixture -Mode headers -Delay 2000 -HeaderTimeout 1;throw 'unexpected success'}catch{$_.Exception.Message | Should Match 'HTTP_TIMEOUT: phase=HEAD_HEADERS'}}
 It 'classifies body timeout with independent cancellation' {try{Invoke-ProbeFixture -Mode body -Delay 2000 -BodyTimeout 1;throw 'unexpected success'}catch{$_.Exception.Message | Should Match 'HTTP_TIMEOUT: phase=RANGE_BODY'}}
 It 'rejects ignored Range before reading a potentially full installer' { $failed=$false; try {Invoke-ProbeFixture -Mode ignored | Out-Null} catch {$failed=$true}; $failed | Should Be $true }
 It 'rejects incorrect Content-Range' { $failed=$false; try {Invoke-ProbeFixture -Mode range | Out-Null} catch {$failed=$true}; $failed | Should Be $true }
 It 'rejects incorrect total length' { $failed=$false; try {Invoke-ProbeFixture -Mode length | Out-Null} catch {$failed=$true}; $failed | Should Be $true }
 It 'retries transient HTTP failure only within the configured bound' {(Invoke-ProbeFixture -Mode retry -Attempts 2).StatusCode | Should Be 200; $script:lastCalls | Should Be 3}
 It 'uses the same bounded probe for both editions and keeps remote SHA check first' {
  $entry=Get-Content (Join-Path $PSScriptRoot '../../scripts/release/release-all.ps1') -Raw
  $entry | Should Match '(?s)foreach\(\$item in \$Targets\).*Test-DDRECRemoteClientTarget.*Test-DDRECDownloadUrl'
  $entry | Should Match 'Max\(60,\[int\]\$config.HttpTimeoutSeconds\)'
 }
}
