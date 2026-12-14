using 'main.bicep'

param apimName = '<your-apim-name>'
param toolsAppId = '<application-id-of-the-library-tools-app-registration>'
param requiredRole = 'Tools.Read'
param contactEmail = '<library-contact-email>'

// When the EBSCO Full Text Finder profile and password are ready:
param enableLinkIQ = false
param linkiqProfile = ''
param linkiqPasswordSecretUri = ''
