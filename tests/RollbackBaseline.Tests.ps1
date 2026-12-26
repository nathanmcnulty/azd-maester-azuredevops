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
      $xml='<test-results name="Pester" total="1" failures="0" errors="0"><test-case result="Success"/></test-results>'
      Assert-BaselineNUnit ([Text.Encoding]::UTF8.GetBytes($xml)) $run $true
      $run.totalTests=2L
      $rejected=$false
      try { Assert-BaselineNUnit ([Text.Encoding]::UTF8.GetBytes($xml)) $run $true } catch { $rejected=$true }
      if (!$rejected) { throw 'Mismatched ingestion accepted.' }
    }
  }
  It 'rejects a lookalike or namespaced XML root despite a matching display attribute' {
    & $module {
      $run=@{totalTests=1L;passedTests=1L;failedTests=0L;otherTests=0L}
      foreach ($root in 'other','test-results xmlns="urn:fixture"') {
        $end=$root.Split(' ')[0]
        $xml="<$root name='test-results' total='1' failures='0' errors='0'><test-case result='Success'/></$end>"
        $rejected=$false
        try { Assert-BaselineNUnit ([Text.Encoding]::UTF8.GetBytes($xml)) $run $true } catch {
          $rejected=$_.Exception.Message -ceq 'baseline.nunit'
        }
        if (!$rejected) { throw 'Expected invalid XML root rejection.' }
      }
    }
  }
  It 'requires classified assertion evidence and enforces the selected findings policy' {
    & $module {
      $row = [pscustomobject]@{caseName='one';result='Failed';errorId='PesterAssertionFailed'}
      $run = [pscustomobject]@{totalTests=1L;passedTests=0L;failedTests=1L;otherTests=0L
        assessment=@{pesterExitCode=1L;failedCount=1L;assertions=@($row)}}
      $xml = [Text.Encoding]::UTF8.GetBytes('<test-results total="1" failures="1" errors="0"><test-case name="one" result="Failure"/></test-results>')
      Assert-BaselineNUnit $xml $run $false
      $rejected=$false
      try { Assert-BaselineNUnit $xml $run $true } catch { $rejected=$_.Exception.Message -ceq 'baseline.findingsPolicy' }
      if (!$rejected) { throw 'Strict findings policy was not enforced.' }
      $row.result='Investigate'
      $run.assessment.failedCount=0L
      Assert-BaselineNUnit $xml $run $true
    }
  }
}
