# Resume Builder deployment — change notes

## Starting point
Copied the earlier Lab 04 `create_app_stack.sh` and `delete_app_stack.sh` into
`final_project/`, and retained the old Uploader/Viewer applications in `previous/`.
The new Node.js apps and tests came from the instructor's final-project handout.

## Changes and reasons

| Area | Change | Reason / how to describe it |
|---|---|---|
| Node.js (local) | Updated from Ubuntu's Node 12 to Node 22; removed conflicting `libnode-dev` | Modern dependencies require a supported runtime; installation failed because an old development package owned a file needed by Node 22 |
| PDF transcription (test) | Removed a stray space in the test ALB hostname `my-alb.example.com` | A line wrap in the PDF caused the Uploader success test to return HTTP 400 instead of redirecting (303) |
| PDF transcription (CSP) | Corrected `unsafe- inline` to `unsafe-inline` in `uploader-app/app.js` | Browser's Content Security Policy must recognize the directive, or the form JavaScript may be blocked |
| IAM | Uploader: `s3:PutObject` under `resumes/`, `ssm:GetParameter` for one parameter | The Uploader creates files and fetches the Gemini API key, but does not need S3 read/list/delete |
| IAM | Viewer: `s3:GetObject` under `resumes/` and three SNS actions for one topic | The Viewer reads stored results and delivers a download link; it cannot list or write S3 objects |
| User-data | gzip-compress app source before base64 encoding; decode+gunzip on EC2 | Each launch template's raw user-data is limited to 16,384 bytes |
| User-data | Add service environment settings: Gemini parameter/model and Viewer port; SNS topic ARN | These tell each application how to reach its external dependencies without embedding secrets |
| Startup | Install Node.js 22 and npm; skip a full OS upgrade at each instance launch | Reduce repeated boot work. This is an optimization, not a measured recovery-time claim |
| Data retention | Apply `resumes/` S3 lifecycle expiration after 1 day | Resume content should not be kept indefinitely |
| Cleanup | Keep SNS and SSM for normal rebuilds; remove both with `cleanup_project.sh` | Rebuilding the compute stack should not delete a confirmed email subscription or secret |
| Security | Do not reopen app port 3000 publicly after deleting the ALB | Keep direct instance traffic blocked when the public load balancer is gone |

## Verification
- Uploader unit tests: 13/13 passed locally after fixing the hostname fixture.
- Viewer unit tests: 13/13 passed locally.
- These tests use mocks; *live AWS deployment and Gemini/SNS/S3 integration are still unverified*.
- Record actual user-data byte counts, target health, end-to-end response time,
  permissions, and cleanup proof after deployment. Never fabricate measurements.

## Operational note on AMIs
A custom AMI could preinstall Node and dependencies, reducing instance initialization.
It requires a separate AMI build and changing the launch template/user-data to avoid
reinstalling components. We kept the standard course workflow to minimize rollout risk
before the presentation. Revisit only after the basic application runs and tests pass.
