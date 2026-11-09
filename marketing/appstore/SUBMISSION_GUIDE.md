# Publishing NXTPTT to the App Store: step by step

Everything to type or upload is in `LISTING.md` (same folder). Screenshots are in
`iphone-6.9/`, `iphone-6.3/`, `ipad-13/` and `watch/`. App Store Connect is at
<https://appstoreconnect.apple.com>.

Your app record already exists (TestFlight uploads created it), so you won't need
"New App".

---

## 1. Account housekeeping (once)

1. **Agreements:** App Store Connect → **Business** (or "Agreements, Tax, and Banking").
   The **Free Apps** agreement must be **Active**. For a free app you don't need banking or
   tax forms.
2. **EU trader status (Digital Services Act):** Business → your account → **Compliance** →
   declare **non-trader** (a free hobby project with no income from the app). A trader's
   address, phone and email appear publicly on the EU App Store; a non-trader's do not. If you
   don't answer, the app won't be offered in the EU.

## 2. Put the privacy policy and support page online

Apple needs two public web addresses. The text is ready in `docs/PRIVACY.md` and
`docs/SUPPORT.md`, and both are published with GitHub Pages:

- repository **Settings → Pages** → Source: **Deploy from a branch** → Branch **main**,
  folder **/docs** → Save. After a minute the pages are at
  `https://coral-coder.github.io/ePTT/PRIVACY` and `https://coral-coder.github.io/ePTT/SUPPORT`.

Open both links in a private browser window to make sure they load without signing in. (If
Pages ever stops working, any free public page, such as Google Sites or Notion "Share to web",
with the same text will do; then change the two URLs in App Store Connect.)

One thing to know: the ad-hoc release workflow (`docs/SETUP.md`, section 4) publishes its
install page on the same Pages site with Source set to **GitHub Actions**. A repository has one
Pages site, so choosing "Deploy from a branch" here turns that install page off. Either accept
that (the public app ships through TestFlight and the App Store), or change the ad-hoc
workflow to publish the two docs pages as well.

## 3. The version: 1.0.1

There is no choice to make. The version is **1.0.1**, the same one TestFlight already has
(builds 21, 22 and 23), and it stays 1.0.1 for this release. Only the build number moves: the
App Store submission is simply the next 1.0.1 build uploaded from `main` after the release
branch is merged.

A build is made by the TestFlight workflow, one of two ways:

- a commit to `main` whose message carries `*u` (archive and upload; the build number goes up
  by one) or `*b` (archive and sign only, nothing uploaded); or
- **Actions → TestFlight → Run workflow** on branch `main`, with **both the version and build
  fields left empty**. The workflow then uploads 1.0.1 with the next build number.

Nothing is tagged. When the build shows up in TestFlight (Apple's processing usually takes
5 to 20 minutes after the upload), it is the one to attach in step 7.

## 4. App Information (left sidebar → General → App Information)

1. **Name:** `NXTPTT: Push to Talk`. If Apple says it's taken, use the alternatives in
   LISTING.md.
2. **Subtitle:** `Encrypted walkie-talkie`
3. **Category:** Primary **Social Networking**, Secondary **Utilities**.
4. **Content Rights:** "No, it does not contain, show, or access third-party content."
5. **Age Rating → Edit:** answer as in LISTING.md: no mature content; **Yes** to messaging and
   chat between users; the newer declarations **Shared Location: No** and **Dating: No**;
   everything else No. Save.
6. **App Encryption Documentation:** because the app's Info.plist declares that it uses
   non-exempt encryption, the export questions appear here, once, instead of on every build.
   Answer as in LISTING.md: uses encryption **Yes**; qualifies for an exemption **No**;
   proprietary or non-standard algorithms **No** (standard algorithms only). This covers every
   build of 1.0.1.
7. Save the page (top right).

## 5. Pricing and Availability (sidebar)

1. **Price:** Free (USD 0.00).
2. **Availability:** All countries or regions, but untick **France** for the first release
   unless the French encryption declaration has been filed.
3. Save.

## 6. App Privacy (sidebar)

1. **Privacy Policy URL:** `https://coral-coder.github.io/ePTT/PRIVACY` → Save.
2. **Data Collection → Get Started:** choose **"No, we do not collect data from this
   app"** → Save → **Publish**. The reasoning (the iCloud relay stores encrypted records on
   the user's behalf and never reads them) is in LISTING.md and in the privacy policy.

## 7. The version page (sidebar → iOS App → 1.0.1 Prepare for Submission)

1. **Version** (top of the page): it must read **1.0.1**. If App Store Connect created the
   page as "1.0", edit the field and change it to 1.0.1; the build can't be attached otherwise.
2. **Previews and Screenshots:**
   - **iPhone 6.9" Display:** drag in `iphone-6.9/1-talk.png` … `6-orbit.png`, in order.
   - **iPhone 6.3" Display:** drag in `iphone-6.3/1-talk.png` … `6-orbit.png`. This set is
     required as well as the 6.9" one.
   - **iPad 13" Display:** drag in `ipad-13/1-talk.png` … `5-orbit.png`.
   - **Apple Watch:** drag in `watch/1-idle.png` and `watch/2-rx.png`.
   - Leave the other sizes empty; Apple scales these down.
3. **Promotional Text**, **Description**, **Keywords:** paste from LISTING.md.
4. **Support URL:** `https://coral-coder.github.io/ePTT/SUPPORT`. **Marketing URL:** optional
   (blank, or the public source URL).
5. **Copyright:** `2026 Coral-coder`.
6. **Build:** click **+ / Add Build** and pick the newest **1.0.1** build (the one from
   step 3). If TestFlight flags the build as "Missing Compliance", pick the documentation
   from step 4.6; once Apple's compliance code is in the Info.plist (`docs/SETUP.md`,
   Export compliance) builds stop asking.
7. **Game Center:** off. **Routing App Coverage:** none.
8. **App Review Information:**
   - Sign-in required: **untick** (there are no accounts).
   - Contact: your first and last name, a phone number, `Coral-coder@proton.me`.
   - **Notes:** paste the reviewer notes from LISTING.md.
   - **Attachment:** a 30–60 second screen recording showing two phones pairing with the
     optical handshake and talking (start a screen recording on one phone, or film both). This
     is the single biggest help: reviewers often have only one device and will otherwise
     reject with "unable to test".
9. **Version Release:** "Manually release this version" (you choose the moment once it's
   approved) or "Automatically release".
10. Click **Save** (top right).

## 8. Submit

1. Top right: **Add for Review** → **Submit to App Review**.
2. Status becomes **Waiting for Review**, then **In Review**. Typically 1–2 days.
3. You'll get an email when it's approved or rejected. If you chose manual release, press
   **Release This Version** when you're ready.

## 9. If Apple rejects it

Reply in **App Review → Messages** (Resolution Center). The most likely points for this app:

- **2.1 (couldn't test):** reviewers had one device. Attach the video and offer a call.
- **2.5.4 (background modes):** push-to-talk and audio are used only to receive and play
  transmissions through Apple's PushToTalk framework and while the talk button is held;
  remote-notification carries the key exchange and relay fetches (already in the notes).
- **1.2 (user-generated content):** point to the Block and Report paragraph in the notes:
  voice goes only between people who paired by choice, Block is permanent, Report emails the
  developer.
- **5.1.1 (privacy):** point them to the policy and the "Data Not Collected" answer, and to the
  relay reasoning in the notes.
- **Name:** if another app or trademark conflicts with "NXTPTT", pick a different name.

## 10. Later

- Keep releasing to TestFlight as usual: `*u` in a commit message on `main`, or Run workflow
  with both fields empty. Each upload is another 1.0.1 build.
- For a future App Store update, you decide the version number at that point; it is not part
  of this release. Then on App Store Connect click **+** next to "iOS App" to make the new
  version page, add its build, fill in **What's New**, and submit. Screenshots and text carry
  over to each new version unless you change them.
- Each year by 1 February: the US encryption self-classification report (email to BIS and
  NSA), as long as the app is on the store.
