function Test-AdoPilotRuntimeError {
    [MaesterTest(Id = 'ADO.9003', Title = 'Synthetic runtime error')]
    [CmdletBinding()]
    param()
    throw [IO.IOException]::new('Synthetic runtime failure')
}
