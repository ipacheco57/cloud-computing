# Uploader stability change

- Fixed PDF line-wrap error in Content Security Policy (`unsafe-inline`).
- Added **one** retry only for Gemini HTTP 503 (`Service Unavailable`). The retry uses the same configured model and API key and waits 750 ms before retrying.
- Both attempts share a maximum 45-second Gemini deadline to stay under the ALB's 60-second idle timeout.
- Do not retry HTTP 429 quota failures or non-503 errors; do not trigger an additional request when Gemini succeeds.
- Log `gemini_retry` with status and model, never the API key or resume contents.
- Return a specific user-facing error after persistent 503, rather than suggesting the API key is necessarily wrong.

This change **mitigates transient overload**, but does not guarantee Gemini availability or prevent failures due to longer outages. The original successful path already sends HTTP 303 to the Viewer on port 8081 after both S3 objects are saved; that redirect was verified in the application's 13 unit tests. The actual AWS redirect still needs a successful live end-to-end test.
