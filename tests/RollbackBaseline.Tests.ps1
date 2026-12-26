BeforeAll {
  $module = Import-Module "$PSScriptRoot/../scripts/Maester.RollbackBaseline.psm1" -Force -PassThru
}
Describe 'Private 2.2 rollback inspection boundary' {
  It 'has no production trust, caller approval switch, network or restore command' {
    { Test-Maester22RollbackBaseline -PacketDirectory $TestDrive -GeneratedRepository $TestDrive } |
      Should -Throw '*noApprovedCapture*'
    @($module.ExportedCommands.Keys) | Should -Be @('Test-Maester22RollbackBaseline')
    $source=Get-Content $module.Path -Raw
    $source | Should -Not -Match 'Invoke-(WebRequest|RestMethod|ADOPSRestMethod)|Start-ADOPSPipeline|Set-Az|Connect-Az'
    $module.ExportedCommands['Test-Maester22RollbackBaseline'].Parameters.Keys | Should -Not -Contain 'ApprovedHash'
  }
  It 'requires real successful test ingestion evidence, including matching case counts' {
    & $module {
      $run=@{totalTests=1L;passedTests=1L;failedTests=0L;otherTests=0L}
      $xml='<test-results total="1" failures="0" errors="0"><test-case result="Success"/></test-results>'
      Assert-BaselineNUnit ([Text.Encoding]::UTF8.GetBytes($xml)) $run
      $run.totalTests=2L
      $rejected=$false
      try { Assert-BaselineNUnit ([Text.Encoding]::UTF8.GetBytes($xml)) $run } catch { $rejected=$true }
      if (!$rejected) { throw 'Mismatched ingestion accepted.' }
    }
  }
}
