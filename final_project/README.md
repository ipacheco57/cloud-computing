# AI Resume Builder
**ITMO 444 — Cloud Computing | Undergraduate Final Project**

A two-tier AWS application that uses Google Gemini to tailor a resume
to a job description. Users can view the result, download a Word
document, or receive a download link through Amazon SNS.

## Architecture

```mermaid
flowchart TD
    A[User Browser] --> B[Application Load Balancer]
    B -->|Port 8080| C[Uploader EC2 / Auto Scaling]
    B -->|Port 8081| D[Viewer EC2 / Auto Scaling]
    C --> E[Google Gemini]
    C --> F[SSM Parameter Store]
    C -->|Save JSON and DOCX| G[Amazon S3]
    C -->|HTTP 303 redirect| A
    D -->|Retrieve resume| G
    D --> H[Amazon SNS]
```

## How It Works

The Uploader accepts a text resume and job description, validates both files,
and uses Gemini to draft a tailored resume. The result is saved to S3 as JSON
and DOCX files.

After saving, the Uploader redirects the browser to the Viewer on port 8081.
The Viewer displays the resume, provides a temporary Word download link,
and supports email delivery through Amazon SNS.

## Project Files

- `uploader-app/` — File handling, Gemini integration, and document generation
- `viewer-app/` — Resume display, downloads, and email delivery
- `samples/` — Fictional inputs used for testing
- `create_app_stack.sh` — Creates or updates AWS infrastructure
- `delete_app_stack.sh` — Removes the deployed infrastructure
- `setup_project_services.sh` — Sets up supporting AWS services
- `DEPLOY_STEPS.md` — Deployment instructions
- `CHANGE_NOTES.md` — Changes made during development

## Testing and Troubleshooting

Both applications passed their automated tests (26 tests total).

Live testing identified temporary Gemini HTTP 503 errors and a browser
redirect issue caused by the Uploader's Content Security Policy.

We added a limited retry for temporary Gemini failures and updated the
security policy to permit redirects to the Viewer. The complete workflow
was subsequently tested successfully.

## Security and Limitations

The Gemini API key is stored in AWS Systems Manager Parameter Store.
Generated documents are stored in S3 with a one-day expiration policy.
Download links expire after one hour.

The public demonstration uses HTTP and does not include user authentication.
Only fictional sample resumes should be uploaded.

## Deployment

See `DEPLOY_STEPS.md` for setup, deployment, testing, and cleanup commands.

This project builds on the course-provided Resume Builder application
and the two-tier AWS architecture covered in earlier labs.
