# cognito module

User pool for staff (admin-created only, e-mail sign-in, 14+ char passwords, optional TOTP MFA), managed login
domain, groups `agents` and `approvers`, one public app client (authorization code + PKCE for people,
ADMIN_USER_PASSWORD_AUTH for scripted tests). Services trust the **ID token** (`aud` = client id).
