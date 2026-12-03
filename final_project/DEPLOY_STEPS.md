# Deploy steps (Ubuntu, final_project directory)

1. Confirm the new script's syntax: `bash -n create_app_stack.sh delete_app_stack.sh cleanup_project.sh`.
2. Keep `.env` private. Ensure it has the earlier Lab 04 resource names plus
   `GEMINI_KEY_PARAM=/itmo-444/gemini-api-key`, `GEMINI_MODEL=gemini-3.1-flash-lite`,
   and a unique `SNS_TOPIC_NAME=resume-mailer-YOURNETID`.
3. Verify your AWS CLI: `aws sts get-caller-identity >/dev/null && echo OK`.
4. Create the SNS topic once and save the returned ARN to your local `.env`.
   Do not put the ARN line in the file twice. (The deployment script expects `SNS_TOPIC_ARN`.)
5. Create a Gemini API key in Google AI Studio. Test the API model you will use.
   **Never put the key in any file, screenshot, or chat.** Read into an invisible
   shell variable and put it in SSM as a SecureString.
6. Before deploying check the previous Lab 04 stack is no longer running.
7. Run `./create_app_stack.sh` and inspect byte-size output, target health, and
   `http://ALB-DNS:8080/` and `http://ALB-DNS:8081/`.
8. Test the full flow with `samples/` files, download, and SNS confirmation.
   The Uploader and Viewer unit tests should each show 13 passes beforehand.
9. For routine rebuilds, `./delete_app_stack.sh` then `./create_app_stack.sh`.
10. After the last use, run `./cleanup_project.sh`; verify no project resources remain.

AWS charges for provisioned resources; remove them after testing/presentation.

## Convenient one-time helper
Run `./setup_project_services.sh` before deployment. It creates the SNS topic,
records the nonsecret ARN in `.env`, and puts your Gemini key in SSM through a
hidden prompt. Have your key from Google AI Studio ready. It will reuse an
existing valid SecureString instead of revealing or overwriting it.
