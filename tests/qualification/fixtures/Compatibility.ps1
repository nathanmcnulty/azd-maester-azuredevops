Describe 'Offline Azure DevOps compatibility' {
    It 'ADO.9005: Pester-format custom test executes' {
        $true | Should -BeTrue
    }
    It 'ADO.9006: Unavailable optional workload stays visible' {
        Set-ItResult -Skipped -Because 'Synthetic unavailable workload'
    }
}
