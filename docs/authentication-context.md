# Authentication context during setup

Azure CLI, Azure Developer CLI, and Microsoft Graph PowerShell maintain
separate authentication state. Sign each tool into the selected tenant through
its normal browser or broker flow.

Post-provision setup verifies the selected subscription and tenant against ARM
before discovering deployment targets. It uses an Azure CLI token bound to that
subscription and tenant for ARM requests. Azure DevOps validation also obtains
its token from Azure CLI. If provisioning or setup cannot acquire a token,
authenticate the failing tool to the selected tenant and retry that operation.

For the outstanding [MFA/token-expiry report](https://github.com/nathanmcnulty/azd-maester/issues/15),
capture the failing command and stage, tool versions, selected subscription
and tenant, and redacted error code/message. Do not include access tokens,
credential-cache files, or unredacted authentication logs. The post-provision
context regression tests cover selected-tenant token handling offline. The
reported MFA failure still needs a live reproduction.

Microsoft Graph delegated setup uses the standard SDK client and verifies the
selected tenant, account and required scopes. Azure DevOps and ARM use Azure CLI
credentials for the selected tenant and subscription. See
[administrator sign-in](operator-authentication.md).
