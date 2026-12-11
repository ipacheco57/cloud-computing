# Lab 06 - Weather Advisor

ITMO 444, Cloud Computing  
December 2026

## What I worked on

For this lab, I deployed two separate applications on AWS. The Weather app takes a ZIP code and looks up the forecast through the National Weather Service. Since the forecast API needs coordinates, the app first converts the ZIP code to a location, then uses the NWS points endpoint to find the correct forecast URL. The Advisor app takes that weather result and asks Gemini for a short suggestion about what to wear. I tested the two apps through an Application Load Balancer instead of connecting to the EC2 instances directly.

The Weather app also saves successful lookups in a PostgreSQL database on RDS. If someone requests the same ZIP code again while the saved forecast is still fresh, it uses the cached result instead of making more external requests. The Advisor has a basic recommendation it can return if Gemini is unavailable. Having both a database and a fallback made the failure tests more useful, since I could see which parts continued working when something else failed.

## Problems I ran into

The part that gave me the most trouble was getting into the Weather EC2 instance to read the journal. I couldn't find the original PEM file, and SSH kept returning a permission denied message. I searched my Windows folders before making a temporary key in Docker and importing its public key into AWS. I updated the Weather launch template, let Auto Scaling replace the instance, and then successfully connected to the replacement. I was able to see the `weather_success` logs, including the ZIP code, whether the result was cached, and the time it took. I saved the successful log in `evidence/25_Weather_EC2_Journal.txt`.

The database outage was another issue, mostly because my first attempts weren't giving consistent results. Some requests went through the load balancer before the Weather target was ready after its restart, so I saw HTTP 502 responses even though I was trying to test database failure. To isolate the problem, I kept the RDS security-group rule blocked and made requests from inside the Weather instance instead. That finally produced the expected result: `/history` returned HTTP 503, while `/weather?zip=60616` still returned HTTP 200 with `cache: unavailable`. The journal showed `db_error` with a database connection timeout. I restored the database rule afterward and confirmed Weather and History both returned HTTP 200. I saved the results in `evidence/26_Database_Failure_Recovery_Evidence.txt`. The app also waits 30 seconds after a database failure before trying again. Without that pause, every request could waste time waiting for the database to time out. It made more sense once I tested the application separately from the load balancer.

For the Gemini test, I temporarily set an invalid key to see whether Advisor would fail or use its backup recommendation. I received three responses marked `source: fallback`. After putting the real key back, the next request returned `source: gemini`. I also have a local Advisor log showing `gemini_error` with HTTP status 400. I couldn't retrieve that same journal line from the original AWS Advisor instance because I didn't have its SSH key, and SSM access wasn't available on that instance. I didn't replace it, since doing that would have removed the old journal I was trying to inspect. The fallback and restoration results are still saved in the evidence folder. The downside is that users might keep getting basic recommendations without realizing Gemini is having a problem, especially if nobody is checking the logs.

I also tested what happened when a Weather EC2 instance was terminated. The Advisor returned HTTP 502 while the Weather service was unavailable. Auto Scaling replaced Weather, and the service was responding again after **76 seconds**. The saved forecasts were still in RDS, so losing the instance didn't mean losing the lookup history. This was a useful difference between keeping data inside a machine and keeping it in a managed database.

## Results from my testing

The application smoke test passed **9 out of 9** checks, including the tests repeated after the recovery work. The Weather and Advisor endpoints both returned HTTP 200 during normal operation. I also tested bad ZIP inputs, checked the history endpoint and verified that a repeat weather request could use the cache. The saved terminal outputs are in the `evidence` folder. For example, `11_Nine_Check_Smoke_Test.txt` is the original smoke test, while `18_Post_Recovery_Smoke_Test.txt` and `22_Final_Integration_Check.txt` contain later runs.

For the cache timing experiment, I used ZIP 94105. The first request was a **miss and took 0.835 seconds**. The second request was a **hit and took 0.079 seconds**. This saves time and avoids unnecessary calls to weather services that may limit how often they can be used. I wouldn't make the weather cache extremely long, though, because the forecast could be out of date by the time someone requests it again.

I also checked the saved records. The `/history` endpoint displayed the ten most recent lookups, and a direct PostgreSQL query counted **11 records** in total. That doesn't mean every request added a record. A request that uses a fresh cached result can reuse a saved lookup, and the history endpoint is designed to display only the latest ten rows.

For the database setup, the AWS results showed PostgreSQL running on `db.t4g.micro`, with encryption enabled and no public access. It was single-AZ, with backup retention set to zero. Both snapshot lists were empty, and a direct connection to port 5432 failed from my local terminal. I was still able to use `psql` from the Weather EC2 instance to query the database. That difference is important because the database should be accessible to the application, not exposed publicly.

The permissions test also behaved as expected. The Weather role could read the database password parameter but not the Gemini key, and the Advisor role could read the Gemini key but not the database password. Testing network access gave a similar result: a direct connection to the Weather instance on port 3000 timed out, but the same app worked through the load balancer.

### Screenshots

This was the working Advisor page for ZIP 60616. The page showed a 32-degree forecast and a clothing suggestion, with Gemini listed as the source. I also saved a JSON result for the same ZIP in `10_AWS_Advisor_JSON.txt`, plus another result for 60618 in `23_Advisor_60618_JSON.txt`.

![Weather Advisor working in the browser](assets/advisor_60616.png)

The next screenshot is from the Weather journal after I recovered SSH access. The logs show `weather_success` and the difference between a cache miss and a hit. One request for 60616 took 297 ms on a miss, while the repeated request took 2 ms on a hit.

![Weather service journal](assets/weather_journal_capture.png)

This is the direct SQL check showing the most recent lookup rows and the count of 11.

![Database rows and count](assets/db_query_11_rows.png)

Here is the separate timing test for ZIP 94105, where the second request was much faster.

![Cache timing test](assets/cache_94105.png)

The RDS configuration check shows the privacy settings and the unsuccessful direct connection attempt.

![Database configuration](assets/rds_configuration.png)

I also captured the completed database outage test. This one was taken after testing from inside the Weather instance, so the result wasn't confused with load-balancer recovery.

![Database failure and recovery](assets/database_outage_pass.png)


## Security questions from Section 15.1

**Secrets.** I stored the Gemini key and database password in SSM Parameter Store instead of putting their values into the app's environment files or EC2 startup scripts. They could still be exposed accidentally through shell history, process arguments, screenshots or logs. I also need to be careful about what gets committed to Git. These files should contain parameter names, not the secret values.

**IAM access.** Each instance role was only supposed to read the parameter its service needed. If both roles were allowed to run `ssm:*` against everything, taking over either service could let someone read or change other secrets. With the current setup, compromising the Advisor's IAM role shouldn't also give permission to read the database password from SSM.

**Network access.** The ALB is public because users need somewhere to send requests. The EC2 application port is restricted to traffic coming from the load balancer's security group. Using a security-group ID as a source applies the rule to instances that belong to that group, rather than trusting a broad range of IP addresses. The RDS database also has no public address. One weakness is that both application tiers share an application security group, so the Advisor tier may be able to attempt database connections even though it doesn't need them. Separate groups for each tier would make that rule tighter.

**Database account.** The application currently uses the database master account. For a real service, I would create a separate PostgreSQL account with only the access needed to read and insert rows in `lookups`. That would limit the damage if an application credential was compromised.

**Encryption and SQL.** The database storage is encrypted, and the app checks the TLS certificate and hostname when connecting. Encrypting traffic alone wouldn't prove it had connected to the intended server. For SQL queries, placeholders such as `VALUES ($1, $2)` keep submitted values separate from SQL instructions. Combining user input directly into a query string would create a SQL-injection risk.

**Backups and deletion.** Disabling RDS backups made sense for this temporary lab database, where I could regenerate the test history. It also meant I did not need to keep or pay for backup storage after the lab. The tradeoff is that there is no point-in-time recovery if the data is lost. For real customer information, I would keep automated backups and test restoration. Deletion of real organizational data should follow the organization's retention rules and the decisions of the people responsible for that data.

**Gemini responses and privacy.** The page escapes text returned by Gemini before showing it in HTML, because an AI response shouldn't be treated as trusted page code. Printing unescaped AI text could let unwanted HTML or scripts run in someone's browser. Only the ZIP and public weather information were sent to Gemini for this lab, not the database password or personal information about a user. I kept the prompt limited to public data because free-tier AI services may use submitted prompts to improve their models. Before using a paid or school account with real users, I would check the service's data-handling rules and get approval for the data being submitted.

**Availability and cost.** Since the Advisor is publicly reachable, repeated requests could use up the Gemini free-tier quota. Rate limiting would help, and the service should be monitored for unexpected traffic. The `source: fallback` and `cache: unavailable` fields also matter because the app can sometimes return a useful answer even when one part of the system fails. Those fields make it clearer when that happens.

## Final cleanup and submission

Once I finished the experiments, I ran the provided deletion scripts for the Weather stack and the RDS database. I then checked AWS directly instead of relying only on the scripts' completion messages. The checks showed no RDS instances, DB snapshots, automated backups, DB subnet groups, load balancers, target groups, Auto Scaling Groups, launch templates, or lab IAM roles remaining. I saved that output in `evidence/30_Final_AWS_Cleanup_Verification.txt`. An SSM parameter under `/itmo-444/` still appeared, but it had a different name from the Lab 06 Gemini parameter, so I left it alone rather than deleting a possible resource from another lab. I also checked the temporary SSH recovery key separately; its deletion result is in `evidence/31_Recovery_Key_Deleted.txt`.

The experiment results aren't all perfectly clean: the first database-outage runs included some HTTP 502 responses while the Weather service was restarting, and I couldn't retrieve the AWS Advisor journal from the older instance. The final direct database-outage test succeeded, and the locally recorded Gemini error plus AWS fallback results are included as separate evidence. I want the report to reflect what I actually observed rather than make every test sound flawless.

<<<<<<< HEAD
When I ran into errors that I couldn't figure out, I first tried looking up solutions on Google. If I was still stuck, I used ChatGPT to help troubleshoot and understand what was going wrong. I tested the suggested fixes myself and checked the results.
=======
I used ChatGPT to troubleshoot errors I couldn't solve through Google and tested the suggested fixes myself.
>>>>>>> 763bae6 (Finalize Lab 06 report)

## Additional Lab 06 screenshots

I also saved screenshots throughout the lab, from the first local API tests to the AWS deployment and failure experiments. These show the results at each stage and provide more detail alongside the terminal evidence.

[View my original Lab 06 screenshots](assets/original-screenshots/)
