using 'main.bicep'

param apimName = '<your-apim-name>'
param toolsAppId = '<application-id-of-the-library-tools-app-registration>'
param requiredRole = 'Tools.Read'
param contactEmail = '<library-contact-email>'

// EBSCO LinkIQ (needs a Full Text Finder subscription). Test against EBSCO's sandbox first:
// linkiqBaseUrl = 'https://sandbox.ebsco.io'. The password is a Key Vault secret; leave it empty
// only for a profile that allows guest access.
param enableLinkIQ = false
param linkiqProfile = ''
param linkiqPasswordSecretUri = ''
param linkiqBaseUrl = 'https://api.ebsco.io'
