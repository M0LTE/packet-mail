# Store forms: answers to copy in

Drafts for Tom. They assume problem reports go to the developer's own feedback server (#53) and that the app has no analytics, ads, accounts or tracking. Check them against the final app before submitting.

## Website URLs

- **Marketing URL:** https://packet-mail.m0lte.uk/
- **Support URL:** https://packet-mail.m0lte.uk/support.html
- **Privacy Policy URL:** https://packet-mail.m0lte.uk/privacy.html (the same text as `docs/privacy.md`)

## Apple: App Privacy ("nutrition label")

App Store Connect, App Privacy, Get Started.

**Do you or your third-party partners collect data from this app?** Choose one:

- **No, we do not collect data from this app** (recommended). Apple lets you leave out data that meets all of its optional-disclosure criteria: collected only infrequently, not part of the app's main purpose, optional for the user, and the user is clearly told what is sent at the moment they send it. "Report a problem" meets all of these: it is used rarely, it is separate from reading and sending mail, nothing is sent unless the user taps Send, and the user sees exactly what is sent first.
- If you would rather be cautious, answer **Yes** and declare only:
  - **Diagnostics, Other Diagnostic Data** (app version, OS version, BBS traffic log). Used for App Functionality. Linked to the user: Yes (the log can contain their callsign). Tracking: No.
  - **User Content, Customer Support** (the description they type). Same answers.

Mail, bulletins, contacts, callsigns and passwords stay on the phone or go only to the BBS the user chose, so they are not "collected" in Apple's sense.

## Permissions

- **Bluetooth:** used only to talk to the user's own radio adapter or TNC. Nothing is collected.
- **Location (Android 11 and older):** Android requires location permission for Bluetooth scanning. The app does not use location.

## Apple: other questions

- **Export compliance:** the app uses no non-exempt encryption (already declared in the build with ITSAppUsesNonExemptEncryption = NO; the feedback upload uses HTTPS from the operating system, which is exempt).
- **Content rights:** the app does not contain, show or access third-party content it doesn't have rights to. (Mail it shows comes from the user's own BBS.)
- **Age rating:** answer None to every content question. Unrestricted web access: No (links in messages open in the browser, the app has no browser of its own). User-generated content: the app is a mail client for the user's own BBS; there is no shared feed inside the app. Expected rating 4+.
- **Category:** Utilities; secondary Productivity.
- **Sign-in required for review:** Yes. Provide the demo BBS details (#35): server, port, user, password, and these notes:

  > Packet Mail is a mail client for amateur (ham) radio packet BBSes. It needs a BBS to connect to, so we run a demo BBS for review. On the first screen, tap Try the demo. It signs in to our demo BBS with sample mail; no account or licence needed. To set it up by hand instead, enter the callsign Q0YOU, any name, and the home BBS Q0DEMO.#42.GBR.EURO, tap Next, then add a connection with the details above (BBS type LinBPQ, FBB port, login name demo, password demo). The demo BBS has sample mail and bulletins and a robot user, Q0BOT, that replies to any personal message you send it. Your copy of the demo mail is private to you, kept for 30 minutes after you last connect, then reset.

  The full notes text is in `demo-bbs/README.md`.

## Google Play: Data safety

Play Console, App content, Data safety.

- **Does your app collect or share any of the required user data types?** Yes (Google counts any data sent off the device, even optional reports).
- **Is all of the user data collected by your app encrypted in transit?** Yes (HTTPS).
- **Do you provide a way for users to request that their data is deleted?** Yes: by emailing app-support@tomfanning.name.
- **Data types collected** (all from optional problem reports; each: collected, not shared, optional, not processed ephemerally, purpose Analytics, which Google defines as including diagnosing and fixing bugs):
  - **Personal info, Name:** the BBS greets the user by name in the traffic log.
  - **Personal info, User IDs:** callsign and BBS login name in the traffic log (never the password).
  - **Messages, Emails:** packet mail headers from listings, and message text if the user ticks the box.
  - **App activity, Other user-generated content:** the description the user types.
  - **App info and performance, Diagnostics:** app and system versions, the BBS version line, the traffic log.
- Nothing else: no email address, location, phone contacts, device IDs, financial or health data. The internet address is used briefly for rate limiting and not stored. Callsigns and mail go only to the user's own BBS, which Google does not count as the developer collecting them.

## Google Play: other forms

- **Content rating (IARC):** category Utility, productivity, communication or other. Answer No to violence, sexuality, language, controlled substances and gambling. Users can interact or exchange content: Yes (it is a mail client), no sharing of location, no digital purchases. Expected rating: Everyone / PEGI 3, possibly with a "Users interact" note.
- **Target audience:** 18 and over is simplest (amateur radio licence holders); avoids the Families policy.
- **Ads:** No ads.
- **App access:** All or some functionality is restricted; give the same demo BBS details and notes as for Apple.
- **Government app, financial features, health:** No.
