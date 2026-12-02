function Test-AdoPilotPermissionError {
    [MaesterTest(Id = 'ADO.9004', Title = 'Synthetic permission error')]
    [CmdletBinding()]
    param()
    throw [UnauthorizedAccessException]::new('Synthetic permission failure')
}
