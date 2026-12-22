# Cowsay Show: Episode Publishing Workflow

This document describes how the `cowsay-scripts` toolkit turns a recorded live show into a published podcast episode: the overall pipeline, every utility script, its flags and arguments, and the external commands it relies on.

> All scripts are written for **zsh** and run **on macOS only**. They depend on `pbcopy`, `qlmanage`, `open` and `stat -f`. Run `episode.sh` and the older scripts from the repository root, because they source their helpers with relative paths (`. ./vars.sh`). The new scripts (`transcribe.sh`, `detect-cut.sh`, `topics.sh`) can be run from anywhere.

---

## 1. Overview

There is no manual step during the show anymore. After the show, the raw recording is transcribed once. That transcript is used to find where the show starts (the intro cut) and when each Trello topic was discussed. The topic times then feed the YouTube description, the website post and its chapter marks.

```
 BEFORE THE SHOW                         AFTER THE SHOW (episode.sh)
 ───────────────                         ───────────────────────────
 trello.sh ──► trello-<ep>.json ──────┐
                                      │   audio.sh
 stream.sh (YouTube title, url) ──────┤
 find-audio.sh (disk) or the stream ──┼─►  raw ─► transcribe.sh ─► detect-cut.sh ─► crop ─► shift transcript
                                      │        ─► preview y/n/<s> ─► compress ─► tag ─► R2 upload (-u)
                                      │
                                      └─► topics.sh (Claude) ─► Records-<ep>.csv ─► comments.sh ─► review y/n/e
                                                                     │
                                          format.sh ◄────────────────┘
                                          topics-<ep>.txt (YouTube, video time)
                                          topics-<ep>.md  (website)
                                          chapters-<ep>.yml
                                              │
                                          yt-align.sh    ─► youtube-offset-<ep>.txt (video vs raw)
                                          template-yt.sh ─► youtube-<ep>.txt → clipboard
                                          template-md.sh ─► post with chapters + video link → _posts/
                                          publish.sh     ─► preview, build, push _site → Cloudflare Pages
                                              └─► episode-out.sh (background) ─► Discord, once on Spotify and Apple
                                          youtube-update.sh ─► description, tags, category,
                                                               Lives playlist, captions → YouTube
```

All per-episode working files are kept in `$COWSAY_DIR/<episode_number>/`.

Only the episode number is needed: the title comes from the episode's YouTube stream, and the recording is found on disk or downloaded from the stream. `episode.sh -a` runs every episode that is on YouTube but not on cowsay.show yet.

### Three timelines

| Timeline | Starts at | Used for |
|----------|-----------|----------|
| **Raw** | start of `raw<ep>.mp3`, pre-show included | `transcript-<ep>.raw.json`, cut detection |
| **Podcast** | the intro cut | the published mp3, `transcript-<ep>.json/.txt`, `Records-<ep>.csv`, website chapters |
| **YouTube** | start of the YouTube video | description timestamps, captions |

- **Podcast time = raw time − cut.** The crop is a plain cut at an offset (`ffmpeg -ss <cut>`), stored in `cut-<ep>.txt` in seconds.
- **YouTube time = raw time − YouTube offset.** The YouTube video doesn't always start where the raw audio does. When the raw audio is YouTube's own download (the file in `~/Downloads`), they match. A local recording can have minutes of pre-show that the video doesn't: for episode 142 it was 171.2 s, almost exactly its intro cut.
- `yt-align.sh` measures the offset per episode into `youtube-offset-<ep>.txt`, and `format.sh` uses podcast time + cut − YouTube offset for the description.

---

## 2. Setup

### 2.1 Dependencies (`requirements.txt`)

| Tool        | Used by | Purpose |
|-------------|---------|---------|
| `ffmpeg`    | `audio.sh`, `transcribe.sh`, `detect-cut.sh`, `template-md.sh` | crop, compress and tag the mp3, make the upload copy, detect silences; `ffprobe` gets the duration |
| `yt-dlp`    | `audio.sh` | download audio from a YouTube URL |
| `curl`      | `providers/elevenlabs.sh`, `audio.sh`, `trello.sh` | ElevenLabs and Trello APIs; check the public mp3 URL |
| `claude`    | `detect-cut.sh`, `topics.sh`, `comments.sh` | Claude Code CLI, headless (`claude -p`), for the greeting, topic detection and the hosts' comments |
| `rclone`    | `audio.sh` | upload the final mp3 to Cloudflare R2 |
| `csvformat` | `format.sh` | change the delimiter of the Records CSV (part of csvkit) |
| `jq`        | most scripts | JSON processing |
| `python3`, `openssl` | `youtube-auth.sh` | the one-time YouTube login (local redirect listener, PKCE); both ship with macOS |
| `git`       | `publish.sh` | commit and push the built site and the site sources |
| `bundler`, `jekyll`, `octopod` | `publish.sh` | serve and build the podcast site |

The scripts do **not** install anything. If a tool is missing they print an error and exit.

### 2.2 `secrets.sh`

This file is gitignored. It holds the Trello credentials and the ElevenLabs API key:

```bash
#!/bin/zsh

API_KEY="1234"                 # Trello
TOKEN="123456789abc"           # Trello
ELEVENLABS_API_KEY="sk_..."    # ElevenLabs speech-to-text
FB_PAGE_TOKEN="EAA..."         # live.sh: Facebook page token (see 5.13)
DISCORD_BOT_TOKEN="..."        # live.sh: the Văcuța Discord bot (see 5.13)
FB_APP_ID="..."                # live.sh: the Văcuța Meta app (see 5.13); FB_PAGE_TOKEN is written by facebook-auth.sh
FB_APP_SECRET="..."
GCAL_HOSTS_GUESTS=("host@example.com" ...)    # live.sh: hosts invited to the hosts' calendar event
```

### 2.3 `vars.sh`

| Variable | Meaning |
|----------|---------|
| `COWSAY_DIR` | Root for working files. Each episode gets its own subfolder |
| `COVER` | Cover image embedded into the mp3 (`$COWSAY_DIR/cow-logo.png`) |
| `COWSAY_SOURCE` | The `_posts/` directory of the cowsay site (Octopod/Jekyll) |
| `SITE_DIR` | The built site (`_site/` in the site sources). A git clone of `SITE_REPO` |
| `SITE_REPO` | GitHub repo of the built site (`CowsayOrg/CowsayOrg.github.io`). Cloudflare Pages deploys from it |
| `GITHUB_CERT_PATH` | SSH key used to push the built site and the site sources |
| `LOCAL_ADDRESS` | Local preview server address (`http://127.0.0.1:4000`) |
| `PUBLIC_ADDRESS` | Public site (`https://cowsay.show/`) |
| `R2_REMOTE` | rclone remote for Cloudflare R2 (`cowsay-episodes`) |
| `R2_BUCKET` | R2 bucket holding the episode mp3s (`cowsay-show-episodes`) |
| `PUBLIC_AUDIO_URL` | Public base URL of the mp3s (`https://episodes.cowsay.show`), matching `download_url` in the site's `_config.yml` |
| `TRANSCRIBE_PROVIDER` | Transcription adapter in `providers/` (`elevenlabs`). The environment overrides it for one run: `TRANSCRIBE_PROVIDER=youtube ./episode.sh -e <ep>` |
| `TRANSCRIBE_LANGUAGE` | Language code sent to the provider (`ron`, Romanian) |
| `ELEVENLABS_MODEL` | ElevenLabs model id (`scribe_v3`) |
| `LLM_MODEL` | Claude Code model alias for `claude -p` (`opus`) |
| `CUT_MARKERS` | Words said on air right before the show starts (`(cut)`) |
| `CUT_SEARCH_WINDOW` | Seconds from the start of the raw audio searched for the start of the show (`600`) |
| `CUT_PAD` | Seconds of silence kept before the first word (`0.3`) |
| `CUT_DEFAULT` | Fallback cut offset in seconds when nothing is detected (`10`) |
| `END_MARKERS` | Phrases that end the episode (`("vă iubește")`) |
| `END_SEARCH_WINDOW` | Seconds from the end of the raw audio searched for them (`1200`) |
| `END_PAD` | Seconds kept after the phrase (`1`) |
| `TRANSCRIPT_BLOCK` | Seconds per `[HH:MM:SS]` line in the transcript given to the LLM (`10`) |
| `YOUTUBE_CHANNEL_STREAMS` | The channel's streams page (`https://www.youtube.com/@cowsay/streams`) |
| `STREAM_SEARCH_DEPTH` | How many of the latest streams are listed (`150`, two per episode) |
| `AUDIO_SEARCH_DIRS` | Where `find-audio.sh` looks for recordings besides the episode folder (`~/Downloads`) |
| `AUDIO_DURATION_TOLERANCE` | Seconds a found recording may differ from the stream duration (`30`) |
| `OBS_RECORDINGS_DIR` | Where OBS saves its recordings (`$COWSAY_DIR/obs-recordings`) |
| `OBS_TAIL` | Seconds of an OBS recording used after the stream's end (`600`) |
| `YT_CLIENT_FILE`, `YT_TOKEN_FILE` | OAuth client and token for the YouTube API (`youtube-client.json`, `youtube-token.json`, gitignored) |
| `YT_LIVES_PLAYLIST` | The "Lives" playlist id |
| `YT_CATEGORY_ID` | YouTube category (`28`, Science & Technology) |
| `YT_LANGUAGE` | Video and caption language (`ro`) |
| `YT_BASE_TAGS` | Tags every episode gets, before the topic titles |
| `YT_CAPTION_NAME` | Name of our caption track, so reruns find it |
| `YT_PRE_SHOW_TITLE` | First YouTube chapter when the video still has the pre-show (`Pre show`) |
| `YT_EDIT_TOLERANCE` | Seconds the video's duration may change before `yt-align.sh` treats it as edited (`5`) |
| `YT_ALIGN_MIN_MATCHES` | Words `yt-align.sh` needs to trust a measured offset (`30`) |
| `TRELLO_BOARD_ID` | The Trello board with the show lists (`KOfBQFVg`) |
| `TRELLO_LINK_EXCLUDE` | Regexes of links never published (Google Docs/Drive, `chatgpt.site`, Trello uploads) |
| `SHOW_TIMEZONE` | Time zone of the show (`Europe/Chisinau`). The post date is the stream's date there |
| `SITE_FEED_URL` | The site's podcast feed, the list of published episodes (`https://cowsay.show/episodes.mp3.rss`) |

### 2.4 Cloudflare R2 (audio hosting)

Episode mp3s are served from R2 at `https://episodes.cowsay.show`. `audio.sh -u` uploads with rclone. Set up the remote once with `rclone config`:

- name: `cowsay-episodes`
- type: `s3`, provider `Cloudflare`
- the account endpoint (`https://<account_id>.r2.cloudflarestorage.com`)
- an R2 API token's access key id and secret

The token needs **Object Read & Write** on the `cowsay-show-episodes` bucket. The upload skips bucket listing and existence checks, so listing permission is not required.

#### Object lock, revisions and the upload log

The bucket has an object lock: an uploaded file can't be deleted or replaced until the lock expires. So when an episode's audio is fixed and uploaded again, it goes up under a new name:

```
cow<ep>.mp3  →  cow<ep>-rev1.mp3  →  cow<ep>-rev2.mp3  …
```

`r2_upload` (in `audio.sh`, helpers in `r2.sh`) picks the name like this. For each candidate, in order, it asks the public URL for the file's ETag, which R2 sets to the file's MD5:
- the ETag equals the local file's MD5: this audio is already uploaded, so the upload is skipped;
- the file exists with other content, or the name is already in the log: it moves on to the next revision;
- the name is free: it uploads under that name.

Every upload is appended to **`$COWSAY_DIR/r2-uploads.log`**, a tab-separated file shared by all episodes:

```
<date UTC>  <action>  <episode>  <file name>  <md5>
```

| Action | Meaning |
|--------|---------|
| `uploaded` | uploaded by `audio.sh -u` |
| `found` | already in the bucket before the log existed (logged with its `Last-Modified` date the first time a revision is chosen) |
| `deleted` | removed by `r2-uploads.sh cleanup` |

An episode's current file is its latest `uploaded`/`found` entry. `template-md.sh` writes that name into the post's `audio: mp3:` field; it falls back to `cow<ep>.mp3` if nothing is logged. If the episode already has a post, `r2_upload` also patches its `audio: mp3:`, `filesize: mp3:` and `duration:` in place. Run `publish.sh` afterwards to deploy it. The feed, the JSON feed and the player all build the URL from that one field (`download_url` + `audio.mp3`).

Fixing an already published episode:

```bash
./audio.sh -e 173 -l ~/Downloads/173-fixed.mp3 -r -u   # uploads cow173-rev1.mp3, patches the post
./publish.sh 173
```

Note that `-r` with a different source file means a new transcription, which is paid. If the source recording didn't change (for example, you're only fixing the crop), keep the same `-l` file and the cached transcription is reused.

#### `r2-uploads.sh`: list and clean up old revisions

```bash
./r2-uploads.sh list [<episode>]     # every file still in the bucket, with upload date and current/old
./r2-uploads.sh cleanup -n           # dry run: show what would be deleted
./r2-uploads.sh cleanup [-v]         # delete the old revisions
```

`cleanup` deletes a file only if it's not its episode's current file and no post in `$COWSAY_SOURCE` references it. A file that's still locked is reported and kept; run `cleanup` again after the lock period. Deleted files are logged as `deleted`. The current file keeps its `-rev<n>` name, so it stays visible that the audio was modified.

### 2.5 Site deploy (Cloudflare Pages)

cowsay.show is served by Cloudflare Pages, which deploys from the GitHub repo `CowsayOrg/CowsayOrg.github.io`. That repo holds the **built** site, not the Jekyll sources. Locally it lives in `_site/` of the site sources, which must be a git clone of it. Jekyll keeps `.git` when it rebuilds `_site/`. Clone it once:

```bash
git clone git@github.com:CowsayOrg/CowsayOrg.github.io.git /Users/user/Code/Cowsay/cowsay-source/_site
```

The Jekyll sources live in a separate repo (`notanios/cowsay-source`). `octopod deploy` (rsync) is no longer used.

---

## 3. Shared helpers

These files are sourced, not executed.

| File | Provides | Behaviour |
|------|----------|-----------|
| `messages.sh` | `print_error`, `print_message`, `print_success` | Colored output: red, blue and green on black |
| `logging.sh` | `prepare_logging <name>` | Creates `.logs/` in the current directory, `cd`s into it, creates `<name>-YYYY-MM-DD-MM-SS.log` and sets its absolute path as `$LOG` |
| `utils.sh` | `prepare_dir <ep>` | Creates `$COWSAY_DIR/<ep>` if it is missing, `cd`s into it and sets `$EPISODE_DIR` |
| `transcript.sh` | transcript and LLM helpers | `validate_transcript`, `shift_transcript <in> <out> <offset>`, `transcript_to_text <in> <out>`, `claude_json <prompt> <schema>`, `fill_template <file> NAME value …` (replaces `@@NAME@@`), and the jq time helpers in `$JQ_TIME` (`hms`, `hmsms`, `secs`) |
| `template.sh` | `render_template <file> NAME=value …` | Fills `{{NAME}}` and the `{{#NAME}}…{{/NAME}}` blocks of the `templates/` files; fails on a placeholder without a value |
| `trello-api.sh` | `trello_get`, `trello_post`, `trello_lists`, `trello_list_by_name`, `trello_list_for_time`, `trello_cards`, `trello_new_list_pos` | The board's lists, the show's list for a date, its cards with their links, and where a new show list goes. Used by `trello.sh`, `trello-next.sh` and `live.sh` |
| `yt-api.sh` | `yt_api`, `google_api`, `google_access_token`, … | Google OAuth token refresh and API calls, for any token file |
| `gcal-api.sh` | `gcal_api`, `gcal_api_json`, `gcal_calendar_url` | Google Calendar API, with its own token (`gcal-token.json`) |
| `discord-api.sh` | `discord_api`, `discord_mentions` | Discord REST calls as the Văcuța bot, and who a message may ping. Used by `live.sh`, `live-now.sh` and `episode-out.sh` |
| `live.py` | `times`, `diff` | For `live.sh`: the live's time in every zone it needs, and what differs between an item and what it should be |
| `vars.sh` | configuration | See [2.3](#23-varssh) |
| `secrets.sh` | credentials | See [2.2](#22-secretssh) |
| `providers/*.sh` | `provider_transcribe <audio> <json>` | Transcription adapters. See [5.4](#54-transcription-providers) |
| `prompts/*` | LLM prompts and JSON schemas | `cut.md` and `cut.schema.json` (greeting), `topics.md` and `topics.schema.json` (topic times). Edit the wording here, not in the scripts |

**Logging note:** the new scripts and `audio.sh` append to the log (`>> "$LOG"`). The older scripts still write with `>`, so their logs only keep the last command's output.

---

## 4. Step-by-step workflow

### Step 1: Prepare the topics in Trello (before the show)

Put the topics as cards in the show's list, named after the show date ("Nov 20"), with their links as attachments or in the description. `episode.sh` fetches them after the show by itself (`trello.sh`), so there's nothing to run beforehand.

### Step 1b: Prepare the live (before the show)

Run `./live.sh` once the subjects are on the Trello list. It schedules the YouTube live, posts it on Facebook and adds it to both calendars. See [5.13](#513-livesh-prepare-the-next-live).

### Step 2: Run the show

Start Streaming in OBS also tells Discord once YouTube is live. See [5.14](#514-live-nowsh-tell-discord-the-live-started).

Nothing to record by hand. Optionally say **"cut"** on air right before the greeting. It makes the intro detection deterministic. Without it, Claude finds the greeting.

### Step 3: Run the pipeline (after the show)

```bash
./episode.sh -e 666 -u     # one episode
./episode.sh -a -u         # every unpublished episode
```

The title is taken from the YouTube stream. The recording is taken from the episode folder or `~/Downloads` (for example the file YouTube Studio downloads, `Live 666_ April's dry run.mp3`), or downloaded from the stream if neither has it. Use `-n`, `-l` or `-y` to override them.

Watch the console. Three steps stop and wait for you:

1. **Audio preview.** The detected cut point and how it was found are printed, and Quick Look plays the cropped file. Answer `y` to continue, or type a number of seconds to re-crop at that offset and preview again. Anything else stops.
2. **Topic review.** The topics with their start times, the quoted phrase each was found by, unplanned additions and skipped topics are printed. Answer `y`, or `e` to edit `Records-<ep>.csv` in a text editor first.
3. **Site preview.** The local site opens in the browser. Answer `y` to build and push it, which deploys it through Cloudflare Pages.

**Cost:** the ElevenLabs transcription is the only paid step, about one call per episode. It is cached by the md5 of the raw audio, so reruns, including `-r`, never pay twice for the same audio. The Claude calls run through the Claude Code CLI.

### Headless mode (for Claude Code)

`COWSAY_HEADLESS=1` makes every script run without touching the desktop: no browser (`open`), no Quick Look, no text editor, no clipboard (`pbcopy`), no colors and no prompts. Each prompt becomes a **gate** that passes only if its name is in `COWSAY_APPROVE` (comma separated: `cut`, `topics`, `site`, `youtube`, `backfill`, or `all`). Otherwise the script prints what there is to review and exits with code 3 and a `NEEDS_REVIEW: <gate>` line. Rerunning with the approval continues from the cached files.

| Gate | Instead of | Shows |
|------|------------|-------|
| `cut` (`audio.sh`) | Quick Look on the crop | the raw transcript lines around the cut; `COWSAY_CUT=<seconds>` sets it by hand (and counts as approved) |
| `topics` (`episode.sh`) | the y/n/e prompt | the review list (or time, title and link count from `Records-<ep>.csv` if it was edited or moved after it) |
| `site` (`publish.sh`) | the local server and the browser | the post's title, date and mp3, and the uncommitted site source changes |
| `youtube` (`youtube-update.sh`), `backfill` (`youtube-backfill.sh`) | the y/n prompt | the diff / the missing videos |

**Cut and topics in one stop.** `episode.sh` runs `audio.sh -p` when headless: an unapproved cut doesn't stop the audio step. The transcript is shifted with the proposed cut, nothing is cropped, built or uploaded, and `audio.sh` exits 4 (`CUT_PENDING`). `episode.sh` then places the topics and stops once with `NEEDS_REVIEW: cut,topics`. If the cut is then changed with `COWSAY_CUT`, the topic times in `Records-<ep>.csv` move by the difference (5.2), so the topics aren't placed again. The audio is cropped once, after the cut is approved.

`./status.sh <ep>...` tells where an episode stands from its files alone (5.1.4), without running anything.

`episode.sh -a` takes its answer from `COWSAY_EPISODES` (`y` or the numbers). The Claude Code skill `.claude/skills/cowsay-episode/` drives the pipeline this way through `run.sh`, which keeps the full output in `$COWSAY_DIR/<ep>/headless.log` and prints only the useful lines.

---

## 5. Utilities reference

### 5.1 `episode.sh`: orchestrator

Runs the whole post-show pipeline for one episode (`-e`) or for every unpublished episode (`-a`).

**Usage**

```bash
./episode.sh -e <number> [-n <title>] [-l <path> | -y <url>] [-u] [-t] [-r <steps>] [-v]
./episode.sh -a [-u] [-t] [-r <steps>] [-v]
```

| Flag | Argument | Required | Description |
|------|----------|----------|-------------|
| `-e` | `<number>` | `-e` or `-a` | Episode number |
| `-a` | – | `-e` or `-a` | Run every episode streamed on YouTube but not published on the site (see `unpublished.sh`) |
| `-n` | `<title>` | no | Override the title (default: the YouTube stream title). Only with `-e` |
| `-l` | `<path>` | no | Override the recording (default: found by `find-audio.sh`). Audio or video. Only with `-e` |
| `-y` | `<url>` | no | Download the audio from this URL instead. Only with `-e` |
| `-u` | – | no | Upload the final mp3 to R2 (passed to `audio.sh`) |
| `-t` | – | no | Test run (passed to `audio.sh`) |
| `-r` | `<steps>` | no | Redo these steps, comma separated (see below). The transcription stays cached |
| `-v` | – | no | Verbose. Enables `set -x` and passes `-v` on to every step |

Without `-e` or `-a` it stops with an error and the usage. `-a` can't be combined with `-e`, `-n`, `-l` or `-y`, and `-l` with `-y`.

**Reruns.** Everything already built is reused, so a rerun (after a review gate, or a failed step) only does what's left: the final mp3 isn't cropped and compressed again (see 5.2), the Trello cards aren't fetched again once `Records-<ep>.csv` exists, and `publish.sh` skips the build when the site has no changes. `-r` redoes chosen steps:

| Step | Redoes | Passed as |
|------|--------|-----------|
| `stream` | the YouTube stream lookup | `stream.sh -r` |
| `audio` | the raw copy and the final mp3; the cut is kept | `audio.sh -r` |
| `cut` | the intro cut detection, replacing a cut set by hand | `audio.sh -c` |
| `topics` | the Trello export and the topic placement (an LLM call) | `trello.sh`, `topics.sh -r` |
| `align` | the YouTube offset | `yt-align.sh -r` |
| `all` | all of the above except `cut` (`-r all,cut` for that too) | |

For example `-r topics` after declining the topics, without touching the audio.

**Sequence (`-e`)**

0. `./stream.sh -e <ep> [-r] [-v]`, then:
   - the title: `-n`, otherwise the one in `stream-<ep>.json`;
   - the source: `-l` or `-y`, otherwise `./find-audio.sh -e <ep>`, otherwise the stream URL.

   If the stream lookup fails, the run only continues when both `-n` and `-l`/`-y` were given.
1. `./audio.sh -e <ep> -l <path> | -y <url> [-u] [-t] [-r] [-c] [-v]`
2. `./trello.sh -e <ep> [-v]` (skipped when `Records-<ep>.csv` exists, unless `-r topics`), then `./topics.sh -e <ep> [-r] [-v]`, then `./comments.sh -e <ep>` (a failure only warns)
3. Review of `topics-<ep>.review.txt` and `comments-<ep>.review.txt`: `y` / `[n]` / `e` (opens `Records-<ep>.csv` and `comments-<ep>.json`). Declining exits with code 3. A topic's title changed at the review: `comments.sh` writes them again
4. `./yt-align.sh -e <ep> [-r] [-v]`
5. `./format.sh <ep> [-v]`
6. `./template-yt.sh <ep>`
7. `./template-md.sh <ep> "<title>"`
8. `./publish.sh <ep> [-v]`. Declining the site preview also exits with code 3
9. `./youtube-update.sh -e <ep> [-v]`. It asks before changing anything, and is skipped until the YouTube API setup is done

`set -euo pipefail` is active, so the first failing step aborts the pipeline.

**`-a`**

1. Lists the unpublished episodes with `./unpublished.sh` and asks before starting:
   - `y` runs all of them;
   - a list of numbers (`174 175`) runs only those;
   - anything else stops.
2. Runs `./episode.sh -e <ep>` with the same `-u -t -r <steps> -v` for each, oldest first. Each episode has its own prompts and is published on its own.
3. A failed episode doesn't stop the others. At the end it prints which episodes are done, which stopped at a review (exit code 3), and which failed.

### 5.1.1 `stream.sh`: the episode's YouTube stream

```bash
./stream.sh -e <episode> [-r] [-v]
```

It lists the latest `$STREAM_SEARCH_DEPTH` streams of `$YOUTUBE_CHANNEL_STREAMS` with `yt-dlp --flat-playlist`, a quick listing that needs no API key. It then picks the stream whose title has the episode number after "live", case-insensitive, so it matches "Live 173: …" and "LIVE DE URGENȚĂ 174: …". The vertical copy, whose title ends in "📱", is skipped.

- **Output:** `stream-<ep>.json` `{id, url, title, duration, episode, vertical_id, streamed_at, date}`. It's reused on later runs; `-r` looks the stream up again.
- **Stream date:** `streamed_at` is when the stream started (yt-dlp's `release_timestamp`; one extra call, since the channel listing has no dates), and `date` is that day in `$SHOW_TIMEZONE`. It's the post date. Files saved before the date existed get it on the next run.
- **Cache:** the channel listing is kept in `$COWSAY_DIR/.streams.json` for 10 minutes, so `-a` lists the channel only once. The helpers are in `yt-helpers.sh`; the API helpers are in `yt-api.sh`.
- **No match:** it fails with a hint to use `-n` and `-l`/`-y`.

### 5.1.2 `find-audio.sh`: the recording on disk

```bash
./find-audio.sh -e <episode> [-v]
```

Prints the recording's path, or nothing if there is none, in which case it's downloaded from the stream. Messages go to stderr. The search order:

1. `raw<ep>.mp3` from an earlier run.
2. Any other audio or video file in the episode folder (generated files excluded).
3. The OBS recording in `$OBS_RECORDINGS_DIR` that covers the stream (see below).
4. `$AUDIO_SEARCH_DIRS` (`~/Downloads`). A file matches if its name either:
   - equals the stream title, ignoring case and punctuation (YouTube Studio replaces `:` and `?` with `_`), or
   - contains "live <ep>".

Audio files come before video files, then newest first. In steps 2 and 4, a file must last as long as the stream within `$AUDIO_DURATION_TOLERANCE` seconds; otherwise it's skipped with a note. A video (`Live 168.mp4`) is fine, because `audio.sh` extracts the audio.

**OBS recordings** (`obs-recording.sh`). OBS records with the stream and goes on after it stops (Settings → General → Output: "Automatically record when streaming" and "Keep recording when stream stops"), into `$OBS_RECORDINGS_DIR/YYYY-MM-DD_HH-MM-SS.mp3`, named after the recording's start on this Mac's clock. The episode's recording is the newest one that covers the whole stream (`streamed_at` and `duration` in `stream-<ep>.json`, within `AUDIO_DURATION_TOLERANCE`), so tests, restarts and a longer recording are fine, and one stopped before the stream ended isn't used. `audio.sh` takes the stream's part of it and up to `OBS_TAIL` seconds after, without re-encoding; what was recorded before the stream is left out. `raw<ep>.mp3.obs` holds the recording's name. The `youtube` transcription provider refuses such audio when it's longer than the stream: for a free run give `-y <stream url>`.

### 5.1.3 `unpublished.sh`: episodes not on the site yet

```bash
./unpublished.sh [-v]
```

Prints, one per line and oldest first, the episodes streamed on YouTube that aren't in the site feed (`$SITE_FEED_URL`). It reads the published numbers from the feed's post links (`/2026/09/08/173.html`).

The feed only holds the latest 20 episodes, so only streams newer than the oldest one in it are considered. Episodes streamed but never published inside that window also show up; for example, 156, 157, 160, 161 and 167 at the time of writing. Answer with only the numbers you want at the `-a` prompt.

### 5.1.4 `status.sh`: where an episode stands

```bash
./status.sh <episode> [<episode>...]
```

Read-only: no network, no YouTube quota, nothing built. For each episode it prints one line per stage, from the files in `$COWSAY_DIR/<ep>/`, the R2 log and the site sources' git state: the stream, the raw audio, the transcript (provider), the cut (method), the mp3 (and whether it's stale against the cut), R2 (whether the uploaded file is this mp3), the topics (and whether they still have to move with the cut), the post (written, committed, pushed) and the YouTube offset. The last line is the next step. For a published episode (post committed and pushed), only a changed mp3 is a next step; files missing from before the current pipeline are not. YouTube itself isn't checked; `youtube-update.sh -e <ep> -n` does that, for about 50 quota units.

---

### 5.2 `audio.sh`: audio builder and uploader

Produces the final tagged mp3, the transcripts and the cut offset, and optionally uploads the mp3.

**Usage**

```bash
./audio.sh -e <number> (-l <path> | -y <url>) [-u] [-t] [-r] [-c] [-p] [-v]
```

| Flag | Argument | Required | Description |
|------|----------|----------|-------------|
| `-e` | `<number>` | yes | Episode number |
| `-l` | `<path>` | one of `-l`/`-y` | Local source recording, audio or video. An mp3 is copied, not moved; anything else is converted to mp3, keeping only the audio |
| `-y` | `<url>` | one of `-l`/`-y` | YouTube URL to download |
| `-u` | – | no | Upload the final mp3 to R2 |
| `-t` | – | no | Test run. Fast stream-copy crop, no compression, no cleanup |
| `-r` | – | no | Rebuild the raw copy and the final mp3 (crop, compression and tags). The cut is kept |
| `-c` | – | no | Detect the cut again, replacing one set by hand |
| `-p` | – | no | Headless only: an unapproved cut doesn't stop the run. The transcript is shifted, the cut review printed, nothing built; exits 4 (`CUT_PENDING`). Used by `episode.sh` |
| `-v` | – | no | Verbose (`set -x`), also passed to `transcribe.sh` and `detect-cut.sh` |

**Files** (in `$COWSAY_DIR/<ep>/`)

| File | Stage |
|------|-------|
| `raw<ep>.mp3` | Unprocessed source (video timeline) |
| `transcript-<ep>.raw.json` | Transcript of the raw audio (from `transcribe.sh`) |
| `cut-<ep>.txt`, `cut-<ep>.info` | Cut offset in seconds, and how it was found (from `detect-cut.sh`) |
| `cropped<ep>.mp3` | Intro removed |
| `transcript-<ep>.json`, `transcript-<ep>.txt` | Transcript shifted to the podcast timeline; JSON, and `[HH:MM:SS]` text for the LLM |
| `compressed<ep>.mp3` | Compressor applied |
| `cow<ep>.mp3` | Tagged, with cover art. This is the deliverable |
| `cow<ep>.mp3.build` | What `cow<ep>.mp3` was built from: cut, mode (test/full), title and year |

**Stages**

| # | Function | What it does | Command |
|---|----------|--------------|---------|
| 1 | `prepare_raw` | Copies `-l` or downloads `-y` into `raw<ep>.mp3`. Skipped if it exists, unless `-r` is given | `cp` / `yt-dlp -x --audio-format mp3` |
| 2 | `transcribe_raw` | Transcribes the raw audio. Cached by audio md5 | `transcribe.sh` |
| 3 | `detect_cut` | Finds the start of the show. Rerun only if the transcript is newer (new audio) or `-c` is given, so a cut set by hand is kept | `detect-cut.sh` |
| 4 | `crop` | Cuts at the offset. In test mode it uses a fast stream copy. Headless, it waits until the cut is approved (the review shows transcript lines, not the audio), so it runs once | `ffmpeg -i raw -ss <cut> cropped` |
| 5 | `shift_to_podcast_timeline` | Shifts the transcript by `−cut` and renders the text version. If `Records-<ep>.csv` exists and was placed with another cut (`Records-<ep>.cut`), moves its times by the difference (Intro stays at 0) | `jq` (`transcript.sh`), `awk` |
| 6 | `preview` | Prints the cut and its evidence and plays the crop (or the reused final mp3) in Quick Look. `y` continues; a number re-crops at that offset (method `manual`); anything else cleans up and exits | `qlmanage -p` |
| 7 | `add_compression` | Dynamic-range compression. Skipped in test mode | `ffmpeg -af acompressor` |
| 8 | `add_metadata` | Embeds the cover and tags: title from `stream-<ep>.json` (else `Live <ep>`), artist `Cowsay Show`, genre `Podcast`, year | `ffmpeg -map 0 -map 1 -metadata … -c copy` |
| 9 | `r2_upload` | Only with `-u`. Picks the file name (`cow<ep>.mp3`, or `cow<ep>-rev<n>.mp3` for a fix; skips the upload if the same audio is already there), uploads it, checks that the public URL answers HTTP 200, logs it in `r2-uploads.log`, and patches the existing post if there is one. See 2.4 | `rclone copyto`, `curl -I` |
| 10 | `clean` | Deletes the cropped and compressed files. Skipped in test mode | `rm -f` |

Stages 4, 7 and 8 are skipped when `cow<ep>.mp3` is up to date: it's newer than `raw<ep>.mp3` and the cover, and `cow<ep>.mp3.build` matches the current cut, mode, title and year. Otherwise, or with `-r`, all three run. So a rerun doesn't re-encode the audio, while a new cut (detected, or typed at the preview) or a renamed stream rebuilds it. The cropped and compressed files are still deleted at the end; they're only needed during a build. A rebuild from the same inputs is byte-identical, so `r2_upload` sees the same md5 and doesn't upload a new revision. Every `ffmpeg` call uses `-nostdin`, so it never swallows your answers to the prompts.

---

### 5.3 `transcribe.sh`: speech-to-text front end

**Usage**

```bash
./transcribe.sh -e <episode> -i <audio_in> -o <json_out> [-v]
```

| Flag | Argument | Required | Description |
|------|----------|----------|-------------|
| `-e` | `<episode>` | yes | Episode number. Files are relative to `$COWSAY_DIR/<ep>/` |
| `-i` | `<audio_in>` | yes | Audio to transcribe |
| `-o` | `<json_out>` | yes | Normalized transcript to write |
| `-v` | – | no | Verbose |

**Sequence**

1. If `<json_out>` exists and `<json_out>.md5` matches the md5 of the input, it exits without calling the provider.
2. It makes a light mono 16 kHz copy for the upload (`ffmpeg -ac 1 -ar 16000 -b:a 48k`). Timing is unchanged.
3. It sources `providers/$TRANSCRIBE_PROVIDER.sh` and calls `provider_transcribe`.
4. It validates the result (`validate_transcript`) and stores the md5.

`TRANSCRIBE_FORCE=1 ./transcribe.sh …` forces a new paid call.

### 5.4 Transcription providers

Adapters live in `providers/`. Each one is sourced by `transcribe.sh` and defines `provider_transcribe <audio_in> <json_out>`, which writes the **normalized transcript**:

```json
{ "provider": "elevenlabs", "language": "ron",
  "segments": [ { "start": 12.34, "end": 15.10, "text": "…", "speaker": "speaker_0",
                  "words": [ { "text": "Salut", "start": 12.34, "end": 12.70 } ] } ] }
```

`segments` with `start`, `end` and `text` are required; `speaker` and `words` are optional. Switching engines means adding `providers/<name>.sh` and setting `TRANSCRIBE_PROVIDER`. See `providers/README.md`.

| Provider | Status | Notes |
|----------|--------|-------|
| `elevenlabs` | ✅ | `POST https://api.elevenlabs.io/v1/speech-to-text` with `model_id=$ELEVENLABS_MODEL`, `language_code`, `timestamps_granularity=word` and `diarize=true`. Keeps the raw response as `<out>.provider.json` and reuses it for the same audio, so a fix in the conversion never needs a new paid call. It groups words into segments on a speaker change, a pause over 1.5 s or a sentence end |
| `youtube` | ✅ | Free. YouTube's automatic captions of the stream (`stream-<ep>.json`), downloaded with yt-dlp, become the transcript (`"provider": "youtube"`, words with times, no speakers). They are on the video's timeline, so the adapter refuses audio whose duration differs from the stream's by more than `AUDIO_DURATION_TOLERANCE`: use it when the audio is YouTube's own download. Rougher than ElevenLabs, good enough for the intro cut and the topics. `youtube-update.sh` doesn't upload such a transcript as captions, YouTube already has them |
| `whisper` | stub | Placeholder for a local `whisper.cpp`/`mlx-whisper` adapter |

---

### 5.5 `detect-cut.sh`: intro cut detection

**Usage**

```bash
./detect-cut.sh -e <episode> [-v]
```

| Flag | Argument | Required | Description |
|------|----------|----------|-------------|
| `-e` | `<episode>` | yes | Episode number |
| `-v` | – | no | Verbose |

- **Inputs:** `transcript-<ep>.raw.json`, `raw<ep>.mp3`.
- **Outputs:** `cut-<ep>.txt` (seconds, e.g. `171.892`) and `cut-<ep>.info` (`<method><TAB><evidence>`).

It tries each step in order and stops at the first that finds a point:

| # | Method | How |
|---|--------|-----|
| 1 | `marker` | Finds the **last** word in `CUT_MARKERS` (default `cut`, case and punctuation ignored) within the first `CUT_SEARCH_WINDOW` seconds. The candidate is the start of the next word |
| 2 | `greeting` | Sends the first `CUT_SEARCH_WINDOW` seconds, as `[seconds] speaker: text` lines, to Claude (`prompts/cut.md`). Claude returns the start of the on-air greeting with a verbatim quote and a confidence, and the answer is snapped to the nearest segment start |
| 3 | snap | Runs `ffmpeg silencedetect=noise=-35dB:d=0.3` over the 8 s before the candidate and moves the cut into the last silence before the first word, keeping `CUT_PAD` seconds of it. With a marker, the cut never goes before the marker word's end: when the marker and the greeting are too close for a silence (episode 175: 0.34 s), it goes to the middle of the quietest 25 ms between them (`astats` RMS), so the marker doesn't leak into the episode |
| 4 | `default` | Uses `CUT_DEFAULT` with a warning |

At the audio preview you can override the cut with a number of seconds, which is recorded with method `manual`.

**The end of the episode** goes to `end-<ep>.txt` (seconds of the raw audio; empty or missing: nothing is cut) and `end-<ep>.info`. No LLM:

| Method | How |
|--------|-----|
| `marker` | The **last** `END_MARKERS` phrase (default "vă iubește", case and punctuation ignored) in the last `END_SEARCH_WINDOW` seconds, plus `END_PAD` seconds, or less if someone speaks sooner |
| `stream` | No phrase, and the audio is an OBS recording: the stream's end, so off-air talk isn't published |
| `none` | No phrase otherwise: nothing is cut |
| `manual` | Set at the preview with `e <seconds, H:MM:SS or full>`, or headless with `COWSAY_END`. Kept on reruns, `-c` detects it again |

An end less than 2 s before the recording's isn't cut. What's after the end isn't in the podcast transcript either, so the topics never see it. The YouTube captions stop where the video does. Episodes built before this keep their audio as it is, unless `-c` is given.

---

### 5.6 `topics.sh`: topic timestamps

**Usage**

```bash
./topics.sh -e <episode> [-r] [-v]
```

| Flag | Argument | Required | Description |
|------|----------|----------|-------------|
| `-e` | `<episode>` | yes | Episode number |
| `-r` | – | no | Regenerate `Records-<ep>.csv` even if it exists |
| `-v` | – | no | Verbose |

An existing `Records-<ep>.csv`, for example a manual export, is kept unless `-r` is given.

**Inputs:**

- `transcript-<ep>.txt` and `transcript-<ep>.json` (podcast timeline);
- `trello-<ep>.json` from `trello.sh` (optional; the old `trello_cards_<ep>.ssv` is read too). Without it, Claude discovers the topics itself, and they have no links.

**Sequence**

1. Numbers the Trello cards and gives Claude each card's name and the start of its description. The links are not sent.
2. Fills `prompts/topics.md` and calls `claude -p --model $LLM_MODEL --tools "" --output-format json --json-schema prompts/topics.schema.json`.
3. Claude returns, for every discussed topic:
   - its start;
   - its own **title**, a short Romanian headline of 3 to 8 words saying what was actually discussed;
   - the **card** it covers, or none;
   - a short verbatim evidence quote.

   It also returns the cards that weren't discussed, and the outro start. One card can be two topics, and substantial topics without a card are included.
4. Validates the result: every time falls inside the audio, and every card number exists.
5. **Refines** each start: it looks for the evidence quote in the segment-level transcript within that line's block and uses the segment's exact start, with milliseconds.
6. **Links:** each topic gets its card's links, copied from `trello-<ep>.json`, so Claude never types a URL.
7. Writes the outputs.

**Outputs**

| File | Content |
|------|---------|
| `Records-<ep>.csv` | Same format as the old Records app export: `"HH:MM:SS.mmm","Title"[,"link1 link2 …"]` (links separated by spaces), with Intro at `00:00:00.000` first, topics in time order and Outro last |
| `Records-<ep>.cut` | The cut the times are based on (the transcript's offset). `audio.sh` moves the times when the cut changes |
| `topics-<ep>.review.txt` | Readable summary for the review step: each topic with its card and number of links, and the cards not discussed |
| `topics-<ep>.llm.json`, `topics-<ep>.timed.json` | Claude's raw answer and the refined times |

---

### 5.6.1 `comments.sh`: what the hosts said, for the news radar

```bash
./comments.sh -e <episode> [-r] [-p] [-v]
```

From `transcript-<ep>.txt` and the topics in `Records-<ep>.csv`, Claude (`prompts/comments.md`) writes 2 or 3 short comments per topic in Romanian: what the hosts thought or argued, never naming them (they're public, on news.cowsay.show's story pages). Titles are Records' own, so they match the post's topics.

| File | Content |
|------|---------|
| `comments-<ep>.json` | `[ { title, comments: [...] } ]`: edit it freely, it's kept while its titles are Records' (`-r` writes it again) |
| `comments-<ep>.review.txt` | Shown at `episode.sh`'s topics review |

`template-md.sh` puts them in the post's front matter as one line, `topic_comments: [...]` (JSON, which YAML reads as it is); cowsay-source's `episodes.json` publishes them with the topics, and the news radar reads it daily. `-p` puts them in an episode already published (`put_topic_comments` in `utils.sh` replaces the line), for the episodes from before.

---

### 5.7 `format.sh`: show notes and chapters

**Usage**

```bash
./format.sh <episode_number> [-v]
```

**Input:** `Records-<ep>.csv`, made by `topics.sh` or exported by hand, plus `cut-<ep>.txt` and `youtube-offset-<ep>.txt`.

**Row rules**

| Column 2 value | Result |
|----------------|--------|
| `moment`, `cut`, *(empty)* | Skipped |
| `Intro` / `Outro` | YouTube line and chapter |
| topic, no link | `HH:MM:SS - Topic` → YouTube; `* Topic` → website; chapter |
| topic + link | `HH:MM:SS - Topic: link` → YouTube; `* [Topic](link)` → website; chapter |
| topic + links | `HH:MM:SS - Topic: link, link` → YouTube; `* [Topic](news page) ([HackerNews](link), [TheVerge](link))` → website: the story's page on the news radar (`$NEWS_STORY_PREFIX`, on a card pushed from its app) is the title's link, the others are named by their source (`source_name`: known sites by name, else the site's own, `HackerNews 2` for a second); without a news page none is the title's |

**Outputs**

| File | Content |
|------|---------|
| `topics-<ep>.txt` | YouTube list on the **YouTube timeline**: Records time + cut (`cut-<ep>.txt`) − YouTube offset (`youtube-offset-<ep>.txt`, from `yt-align.sh`), rounded. When the video starts at least 10 s before the Intro (it isn't cut, so it still has the pre-show), the first line is `00:00:00 - Pre show` (`$YT_PRE_SHOW_TITLE`) and the Intro gets its real time; otherwise the Intro is `00:00:00`, as YouTube chapters require. Without an offset file the video is assumed to start with the raw audio. Old `HH:MM:SS` cut files from the manual era are read as seconds; without an offset file they shift nothing, as before |
| `topics-<ep>.md` | Website bullet list |
| `chapters-<ep>.yml` | Octopod chapter lines `  - 'HH:MM:SS.mmm Title'` (podcast time, sorted; `'` doubled for YAML) |

---

### 5.7.1 `yt-align.sh`: where the YouTube video starts

```bash
./yt-align.sh -e <episode> [-r] [-d <seconds>] [-v]
```

It measures the YouTube offset: how many seconds into `raw<ep>.mp3` the YouTube video starts.
- **With captions:** it downloads YouTube's automatic Romanian captions with yt-dlp (free, no login) and matches words that occur only once in both them and `transcript-<ep>.raw.json`. The offset is the median time difference. It's trusted with at least `$YT_ALIGN_MIN_MATCHES` (30) matches, 80% of them within 2 s of the median. Episode 142: 489 of 492 words, 171.239 s.
- **Without captions:** YouTube adds them a while after the stream. It then falls back to the difference in duration, if that's over 15 s, and otherwise to 0. Run it again with `-r` once YouTube has captions.
- **After an edit on YouTube:** `-d` is the video's current duration (`youtube-update.sh` passes it). If it differs from `duration` in `stream-<ep>.json` by more than `$YT_EDIT_TOLERANCE` (5 s), the video was trimmed in YouTube Studio: the new duration is saved and the offset measured again. Automatic captions that still run past the new end are from before the edit and are ignored. Without usable captions, it assumes everything was cut from the start: new offset = old offset + how much shorter the video got (method `trim`). Run it again with `-r` once YouTube has new captions to measure it exactly.
- **Output:** `youtube-offset-<ep>.txt` (seconds, `%.3f`) and `youtube-offset-<ep>.info` (method and evidence). It's reused unless `-r` is given or the video was edited.

### 5.8 `template-yt.sh`: YouTube/Facebook description

**Usage**

```bash
./template-yt.sh <episode_number>
```

- **Input:** `topics-<ep>.txt`.
- **Output:** `youtube-<ep>.txt`: `templates/live-description.txt` (the Romanian header and footer, shared with `live.sh`) with the topics. It is copied to the clipboard with `pbcopy`.

### 5.9 `template-md.sh`: website post

**Usage**

```bash
./template-md.sh <episode_number> ["<episode_title>"]
```

The title is optional; without it, the title in `stream-<ep>.json` is used.

- **Inputs:** `cow<ep>.mp3`, `topics-<ep>.md`, `chapters-<ep>.yml` (optional) and `r2-uploads.log` (the uploaded file name).
- **Output:** `YYYY-MM-DD-<ep>.md`, copied to `$COWSAY_SOURCE`. It contains:
  - front matter with the title (`'` doubled for YAML), date, `duration` (from `ffprobe`), `audio: mp3` (the current R2 name, for example `cow173-rev1.mp3`), `filesize` (from `stat -f%z`), **`chapters`** and, with `comments-<ep>.json`, `topic_comments` (`comments.sh`);
  - the Podigee player tag;
  - the header, the topics and the footer.

**Post date:** the day the episode was streamed (`date` in `stream-<ep>.json`), so an old episode run through the scripts isn't dated today. It falls back to today only without a stream date.

If a post for the episode already exists in `_posts`, it's regenerated in place, so there's never a second post for the same episode. Its date depends on whether it's committed:
- **Committed:** it keeps its date even when that differs from the stream date. The date is in its URL and its feed id, and changing them would make podcast apps see a new episode. You get a warning.
- **Not committed:** a post with the wrong date is moved to the stream date.

The Podigee player shows the chapters (Octopod reads `chapter[0..12]` as the start), and the RSS feed publishes them as `psc:chapters`.

### 5.10 `publish.sh`: site preview, build, deploy and git push

**Usage**

```bash
./publish.sh <episode_number> [-v]
```

| # | Action | Command |
|---|--------|---------|
| 1 | Load the GitHub key | `ssh-add $GITHUB_CERT_PATH` |
| 2 | Go to the site root and check that `$SITE_DIR` is a git repo | `cd`, `git rev-parse` |
| 3 | Start the local server, wait until it's up, and open the preview. If the server dies or doesn't start within 2 minutes, it stops with an error | `bundle exec octopod s &`, `open` |
| 4 | Ask `y/[n]`, then stop the server. Any answer other than `y` exits with code 3 | `read`, `kill` |
| 5 | Build the site into `$SITE_DIR` | `bundle exec octopod b` |
| 6 | Deploy: commit and push `_site` to `$SITE_REPO`, which Cloudflare Pages deploys | `git -C $SITE_DIR add -A`, `commit`, `push` |
| 7 | For a new episode (its post isn't in git yet), start `episode-out.sh` in the background ([5.15](#515-episode-outsh-tell-discord-the-episode-is-out)) | `episode-out.sh -e <ep>` |
| 8 | Open the live site, then commit and push the site sources | `open`, `git add .`, `commit`, `push` |

**Nothing to publish.** Before step 3 it checks whether there is anything to deploy: no uncommitted changes in the site sources, and `$SITE_DIR` committed and pushed. Then the episode is already live, so it skips the preview, the build and the `site` gate; it only pushes the site sources if they have unpushed commits, and exits 0. `PUBLISH_FORCE=1 ./publish.sh <ep>` builds anyway.

The preview server keeps running until you answer, so the page can be browsed. It's also stopped when the script ends any other way (an `EXIT` trap). `set -x` is on only with `-v`.

**No job control (`set -m`).** An earlier version turned it on to manage the background server. With job control, a `publish.sh` started from `episode.sh` is not in the terminal's foreground, and macOS stops it (`SIGTTIN`, state `T` in `ps`) as soon as it reads the answer. The run then hangs with no prompt, as happened with episode 174. Don't add it back. Background jobs and `kill` work without it.

**Next show's Trello list.** At the end (also when there was nothing to publish), it runs `./trello-next.sh`, which makes the list for the next live (`LIVE_WEEKDAY` at `LIVE_TIME` in `LIVE_TIMEZONE`, like `live.sh`), named like `Dec 8`, first among the show lists. It does nothing when a list for that date already exists, and a Trello error only prints a message: the publish still succeeds. Run it by hand with `./trello-next.sh [-d YYYY-MM-DD] [-n]` (`-n`: only say what it would make).

### 5.10.1 `youtube-update.sh`: update the YouTube videos

```bash
./youtube-update.sh -e <episode> [-t "<title>"] [-n] [-r] [-v]
```

It updates, through the YouTube Data API:

| What | Main video | Vertical 📱 video |
|------|------------|-------------------|
| Description: `youtube-<ep>.txt` with `🎧 Episodul ca podcast: <post url>` on top. The timestamps make YouTube's chapters | yes | yes, with `▶️ Versiunea orizontală: <main video>` on top |
| Tags: `$YT_BASE_TAGS`, then the topic titles without the `[Name]` prefix and without commas (a comma in a tag breaks the whole list), up to YouTube's 500 characters. Compared regardless of order, since YouTube returns them sorted | yes | yes |
| Category `$YT_CATEGORY_ID` (28, Science & Technology), language `$YT_LANGUAGE` (ro) | yes | yes |
| "Lives" playlist (`$YT_LIVES_PLAYLIST`), skipped if it's already there | yes | no |
| Captions `$YT_CAPTION_NAME` from `transcript-<ep>.raw.json`, shifted to the YouTube timeline, at most about 6 s or 80 characters per cue (`youtube-captions-<ep>.srt`) | yes | no |

The title is left as it is on YouTube, unless `-t "<title>"` is given: the main video gets that title, the vertical one the same with ` 📱`, and `stream-<ep>.json` is updated to match.

- **Review first:** it shows a diff between what's on YouTube and what's proposed, then asks y/[n]. Nothing is written without a `y`.
- **Flags:** `-n` is a dry run; without the login it shows the proposed content only. `-r` replaces our caption track if it's already there. Without `-r`, an existing track is kept.
- **Edited videos:** if you trim the video in YouTube Studio (say, cut off the pre-show), run `./youtube-update.sh -e <ep>` again once YouTube has processed the edit. It notices the new duration, measures the offset again (`yt-align.sh -d`), rebuilds `topics-<ep>.txt` and `youtube-<ep>.txt` (`format.sh`, `template-yt.sh`: the `Pre show` chapter goes away when the video now starts at the Intro), and replaces our captions, as if `-r` were given. A dry run (`-n`) rebuilds these local files too, but changes nothing on YouTube.
- **Before the one-time setup:** it prints a note and exits 0, so `episode.sh` keeps working.
- **Quota:** about 600 of the 10,000 daily units per episode: 50 per video update, 51 for the playlist, 450 for the captions.

### 5.10.1.1 `youtube-notes.sh`: show notes for an already published episode

```bash
./youtube-notes.sh -e <episode> [-t "<title>"] [-r] [-n] [-v]
```

For episodes whose post is on the site but whose YouTube description is still the stream's template. It needs neither the audio nor a paid transcription. The only change to the post is its chapter marks:

1. `stream.sh`.
2. If there is no `Records-<ep>.csv` (or with `-r`): YouTube's automatic captions as `transcript-<ep>.raw.json` (`providers/youtube.sh`). They are on the video timeline, so `cut-<ep>.txt` and `youtube-offset-<ep>.txt` are 0. Then the planned topics: `trello.sh`, or, without a Trello list, the topic list of the post (`### Temele săptămânii`). Then `topics.sh -r`.
3. `format.sh`, `template-yt.sh`, `youtube-update.sh` (with `-t` and `-n` passed on).
4. The chapters go into the post's `chapters:` too (`patch_post_chapters` in `r2.sh`), so the site player shows them. They are on the video timeline, so this only happens when the post's `duration:` is within 15 s of the video's; otherwise it says so and leaves the post alone. With `-n` it only says what it would write. `./publish.sh <ep>` puts them on the site.

An existing `Records-<ep>.csv` (an old manual export) is used as it is: the old Records app marked the times on the stream, so they fit the video. In November 2026 this filled 155, 158, 159 and 162–173, and named 166 and 168–172.

### 5.10.2 `youtube-backfill.sh`: complete the Lives playlist

```bash
./youtube-backfill.sh [-n] [-v]
```

It adds, oldest first, the episode streams newer than the newest episode already in "Lives". Older ones are left alone. It lists them and asks first; `-n` only lists them. The playlist is read with yt-dlp (free), and each insert costs 50 units. In November 2026, episodes 155 to 174 were missing: 19 videos, since 165 has no video.

### 5.10.3 YouTube API setup (once)

Writing to YouTube needs OAuth; an API key can only read.

1. In [Google Cloud Console](https://console.cloud.google.com/), pick or create a project and enable **YouTube Data API v3** (APIs & Services → Library).
2. Set up the **OAuth consent screen** (Google Auth Platform → Branding / Audience):
   - type External;
   - add your account as a test user;
   - the app stays in **"Testing"**: publishing it needs a privacy policy and terms. So a login lasts 7 days. When a script says the token is expired or revoked, run `./youtube-auth.sh` (and `./youtube-auth.sh -c` for the calendars) again. `live.sh` offers this by itself.
3. Under **Clients**, create an OAuth client of type **Desktop app**. Download its JSON to `youtube-client.json` in the scripts folder. It's gitignored.
4. Run `./youtube-auth.sh`. The browser opens; sign in and **choose the Cowsay channel** if Google asks which account or brand account. The refresh token is saved to `youtube-token.json` (gitignored, mode 600), and the script prints the channel it logged in as.

The scripts then refresh the access token by themselves, with no browser (`yt-api.sh`). If it ever stops working, run `./youtube-auth.sh` again.

### 5.11 `trello.sh`: Trello topics and their links

```bash
./trello.sh -e <episode> [-l "<list name>"] [-v]
./trello.sh "<list name>" <episode>      # old form, still works (Raycast)
```

The board (`$TRELLO_BOARD_ID`) has one list per show, named after the show date in various forms ("Nov 20", "28 July", "16th of September", "8 окт").
- **Finding the list:** without `-l`, it matches the day and month in each list's name, including archived lists, against the stream date from `stream-<ep>.json`. If it has no date yet, it runs `stream.sh`. If several lists match, it takes the one created last before the stream; the creation time is encoded in the Trello id. Months can be written in English, Romanian or Russian.
- **Links of a card:** its attachments, then the URLs in its description. A description with more than 3 different URLs is a pasted article, not a list of sources, so only its first URL is taken.
  - Tracking parameters (`utm_*`, `fbclid`, `gclid`, `mc_*`, `_bhlid`, `ref_src`) are removed, then duplicates.
  - Links matching `$TRELLO_LINK_EXCLUDE` are dropped. These are private prep notes that must not end up in a public description: Google Docs and Drive, `chatgpt.site` pages, private ChatGPT and Claude conversations (`chatgpt.com/c/…`, `claude.ai/chat/…`), and files uploaded to Trello (they need a Trello login).
  - Newsletter redirect links (`elink….dupple.com`) are kept as they are: they sit behind a Cloudflare bot check, so the real URL can't be looked up by a script.
- **Output:** `trello-<ep>.json`: `{list: {id, name}, cards: [{name, links, desc}]}`. Auth comes from `API_KEY` and `TOKEN` in `secrets.sh`.

`episode.sh` runs it before `topics.sh`. If it finds no list, the run continues without links.

**How links are shown** (`format.sh`):
- with one link, the whole title is the link: `* [Title](url)` on the site, `Title: url` on YouTube;
- with several, they're listed: `* Title ([link1](url1), [link2](url2))` on the site, `Title: url1, url2` on YouTube.

`format.sh` drops the `$TRELLO_LINK_EXCLUDE` links again, so they're filtered out of old manual Records files and of topics copied from a post too.

### 5.12 `.mcp.json` and `trello-mcp.sh`

Claude Code's project MCP config. It loads the Trello MCP server (a local `mcp-server-trello` build, board `KOfBQFVg`) when Claude Code runs in this directory. The shell scripts don't use it.

`.mcp.json` holds no credentials: it starts `trello-mcp.sh`, which reads `TRELLO_MCP_API_KEY` and `TRELLO_MCP_TOKEN` from `secrets.sh` and runs the server with them.

---

### 5.13 `live.sh`: prepare the next live

Before the show: one run schedules the YouTube live, posts it on the Facebook Page and Instagram, announces it on Discord and adds it to the hosts' and the public Google Calendar.

**Usage**

```bash
./live.sh                 # next live: next Tuesday 11:00 Vancouver, episode = last streamed + 1
./live.sh -n              # dry run: shows everything, changes nothing, saves nothing
./live.sh -e 176 -d 2026-12-08 -t 11:30
./live.sh -p              # pick the subjects again (a rerun reuses the saved title)
./live.sh -s "3,1,5" -y   # no questions: these cards in the title, create/update without asking
./live.sh -T              # no topics block in the description
./live.sh -k              # list the YouTube stream keys, for YT_LIVE_STREAM_ID
./live.sh -c              # list the Discord servers, channels and roles the bot sees
```

**What it does, in order**

1. **Logins.** Checks the YouTube and Calendar tokens, the Facebook page token (and its reach to Instagram) and the Discord bot before anything else. A dead Google token (they expire 7 days after login, see [5.10.3](#5103-youtube-api-setup-once)) is offered a login on the spot. Nothing is created until all of them work.
2. **Episode and time.** The episode is the last one streamed on YouTube + 1 (a scheduled live that hasn't run yet doesn't count). The time is the next `LIVE_WEEKDAY` at `LIVE_TIME` in `LIVE_TIMEZONE`.
3. **Subjects.** Lists the cards of the show's Trello list (found by the live's date, like `trello.sh`). You pick up to `LIVE_MAX_TOPICS`, in order. Claude (`claude -p`, `LIVE_TITLE_MODEL`, `prompts/live-title.md`) turns the picked cards (name and the start of the description) into short subjects, in the tone of the last `LIVE_TITLE_EXAMPLES` post titles, and you can edit the title it makes: `Live 175: A, B, C` (`LIVE_TITLE_FORMAT`). If Claude fails, the card names are used as they are; `LIVE_TITLE_LLM=false` always uses them.
4. **Preview.** Prints the title, the YouTube description, the Facebook post, the Instagram caption, the Discord message and event, and both calendar texts, then asks to go on. Headless: gate `live`.
5. **YouTube.** Schedules the broadcast (`YT_LIVE_PRIVACY`, auto start/stop; OBS picks it and binds its stream), sets category, language and tags, adds it to the Lives playlist, and sets `LIVE_COVER` as its thumbnail (once per live, again if the cover file changes; without one YouTube shows the channel banner, cropped). About 250 quota units.
6. **Facebook.** Posts the short `facebook-post.txt` text (title, day and hour, topics) on the page with the YouTube link as its preview card, published right away. Reruns edit the text.
7. **cwsy.link/live.** Points `cwsy.link/$LIVE_SHORT_SLUG` at the new live (`cwsy edit`, or `cwsy add` the first time). It's the Instagram bio link, set once in the app, since the API can't edit a bio. It's also the address the Instagram caption names.
8. **Instagram.** A photo post of the cover with `instagram-caption.txt`. Instagram fetches the image from the live's YouTube thumbnail URL, which is why YouTube comes first. Links in captions aren't clickable, and the API can't edit a caption: a rerun only reports a difference. To change it, edit it in the app, or delete the post and rerun.
9. **Discord.** The bot posts the announcement in `DISCORD_CHANNEL_ID` (`discord-message.txt`), pinging nobody unless `DISCORD_MENTION` is set. The start is written as `<t:…:F>`, so everyone sees it in their own time zone, with a countdown. The YouTube link shows a preview card. With `DISCORD_EVENT=true` it also creates a scheduled event on that server: an external event with the YouTube link as location, `discord-event.txt` as description and the cover as image. People can press "Interested" and Discord reminds them when it starts. Reruns edit both (editing the message doesn't ping again), and an event made by hand with `Live <n>` in its name is reused.
10. **Calendars.** The hosts' event (`Cowsay Live <n>`, the room link as location, the Trello board and room links, a 30-minute reminder, the hosts invited) and the public one (`🎙️ Cowsay Live <n>: …`, the YouTube link).

**Reruns and things made by hand.** Everything made is saved in `live-<ep>.json`. A rerun compares each item with what it should be now, prints only what differs (title, time, description, location, reminders, missing guests) and asks before updating it in place. So a rerun with another time (`-t`) or other subjects (`-p`) moves everything along. Links and RSVPs stay. Guests are only added, never removed. Before creating, it also looks for a live or event made by hand: an upcoming broadcast with `Live <n>` in the title, or a calendar event that day with `Live <n>` in its title or overlapping the slot with "Cowsay" in it. It offers to use that one instead of making a duplicate (several found: you pick; with `-y`, it stops). The Facebook post is only known by its saved id; its link can't be edited, so for a new link delete the post and rerun.

**Templates** (`templates/`, filled by `template.sh`): `live-description.txt` (YouTube, shared with `template-yt.sh`), `facebook-post.txt`, `instagram-caption.txt`, `discord-message.txt`, `discord-event.txt`, `calendar-hosts.txt`, `calendar-public.txt`. Values: `{{TITLE}} {{EPISODE}} {{DATE}} {{TIME}}` (the audience's day and hour, `SHOW_TIMEZONE`, in Romanian) `{{TOPICS}}` (the list's cards, one `- name` per line) `{{DESCRIPTION}} {{ROOM_URL}} {{DIRECTOR_URL}} {{TRELLO_URL}} {{TRELLO_BOARD_ID}} {{YOUTUBE_URL}} {{FACEBOOK_URL}} {{LIVE_URL}}` (cwsy.link/live, or the YouTube link without `LIVE_SHORT_SLUG`) `{{EPOCH}}` (the start as a Unix time, for Discord's `<t:{{EPOCH}}:F>`) `{{MENTION}}`. `{{#NAME}}…{{/NAME}}` keeps a block only when NAME isn't empty. A placeholder without a value stops the script, so a typo never gets published.

**Setup (once)**

1. **Google Calendar.** Enable the **Google Calendar API** in the same Google Cloud project as YouTube, then run `./youtube-auth.sh -c` and sign in as **Cowsay Admin**, the owner of both calendars. It saves `gcal-token.json` and checks it can read both. The calendar ids are `GCAL_HOSTS_ID` and `GCAL_PUBLIC_ID` (Calendar settings → the calendar → Integrate calendar).
2. **Hosts.** Their emails go in `GCAL_HOSTS_GUESTS` in `secrets.sh` (kept out of git).
3. **Stream key: nothing to do.** OBS, signed in to YouTube, picks the scheduled broadcast (Manage Broadcast → select it) and binds its own stream, so `YT_LIVE_STREAM_ID` stays empty. Only when streaming without OBS's YouTube integration: `./live.sh -k` lists the named keys; put one's id in `YT_LIVE_STREAM_ID`, or `new` for a fresh key per live (printed when it's made).
4. **Facebook and Instagram.** One Meta app, **Văcuța**, posts on both. It's type Business and stays in Development mode, which is enough for accounts with a role on the app, so no privacy policy or app review is needed.
   1. Instagram must be a professional account (Creator or Business) linked to the Facebook Page: Page settings → Linked accounts → Instagram.
   2. The app's `FB_APP_ID` and `FB_APP_SECRET` (developers.facebook.com → the app → App settings → Basic) go in `secrets.sh`.
   3. `./facebook-auth.sh`: in the Graph API Explorer, pick the app, add `pages_show_list, pages_read_engagement, pages_manage_posts, instagram_basic, instagram_content_publish, business_management`, generate a user token (allow the Page and the Instagram account) and paste it (hidden). The script turns it into a Page token that doesn't expire, saves it as `FB_PAGE_TOKEN` in `secrets.sh` (made private), saves `FB_PAGE_ID` and `IG_USER_ID` in `vars.sh`, and checks both. Run it again if the token is ever revoked (a password change, or the app removed from the Page). Until it's set, the posts are skipped.
5. **Discord.** `live.sh` posts as its own bot, **Văcuța** (not the Cowsay News one), through the REST API only: no gateway, no intents, it doesn't need to be online.
   1. Its token goes in `secrets.sh` as `DISCORD_BOT_TOKEN` (discord.com/developers → the application → Bot → Reset Token).
   2. It's invited with exactly the permissions it needs: View Channel, Send Messages, Embed Links, Read Message History (to read its message back on reruns), Mention @everyone, Create Events, Manage Events (to reuse an event someone made by hand). To invite it again: `https://discord.com/oauth2/authorize?client_id=1575337331534209166&scope=bot&permissions=17600776195072`.
   3. `./live.sh -c` lists the channels and roles it sees. The channel is `DISCORD_CHANNEL_ID` in `vars.sh` (#live). The announcement pings nobody; to ping a role, copy its `<@&id>` from that listing into `DISCORD_MENTION`.

### 5.14 `live-now.sh`: tell Discord the live started

OBS runs it on Start Streaming, through `obs-live.lua`. It waits until YouTube says the broadcast is live, then the Văcuța bot posts `templates/discord-live.txt` in `DISCORD_CHANNEL_ID`, as a reply to `live.sh`'s announcement, pinging `DISCORD_LIVE_MENTION`.

```bash
./live-now.sh             # by hand, also mid-show: the latest live prepared with live.sh
./live-now.sh -e 176
./live-now.sh -n          # dry run: the broadcast's status and the message, posts nothing
```

- **Which live:** the highest episode with a `live-<ep>.json`. In OBS, pick that same broadcast: if another one goes live, nothing is posted.
- **Once per live:** the message's id is saved in `live-<ep>.json`, so stopping and starting the stream doesn't ping again. To post again, remove `.discord.live_message_id` from it.
- **Waiting:** it asks YouTube every 15 seconds and gives up after `LIVE_NOW_WAIT` seconds.
- **Title:** the one on YouTube at that moment.
- **Problems** (the YouTube login expired, YouTube never went live, Discord refused) show as a macOS notification and are in `.logs/live-now-*.log`. Fix it and run `./live-now.sh` by hand.

**Setup (once):** in OBS, Tools → Scripts → `+` → `obs-live.lua` in this folder. It must stay in this folder, next to `live-now.sh`.

### 5.15 `episode-out.sh`: tell Discord the episode is out

`publish.sh` starts it in the background after pushing a new episode. It waits until the episode is on cowsay.show, Spotify and Apple Podcasts, then the Văcuța bot posts `templates/discord-episode.txt` in `DISCORD_EPISODE_CHANNEL_ID` (#general). It pings nobody.

```bash
./episode-out.sh -e 666 -n    # dry run: checks once, shows the message, posts nothing
./episode-out.sh -e 666       # by hand, e.g. after a restart of the Mac
./episode-out.sh -e 666 -a <apple link> -s <spotify link>   # links copied from the apps: those aren't checked
```

- **How it's found** (`episode_out.py`, no logins): on the site by the post's link in `SITE_FEED_URL`; on Apple by the title, on the show's page on podcasts.apple.com in `APPLE_STORE` (the directory the Podcasts app reads), then by the post's link in Apple's lookup API, which Apple keeps as the episode's id but which can list a new episode hours later; on Spotify by the title, in the show's embed page. That page isn't an official API and holds only the latest episode, so an older one is never found there.
- **Waiting:** a check every `EPISODE_OUT_INTERVAL` seconds, at most `EPISODE_OUT_CHECKS` of them (6 hours). Time the Mac sleeps doesn't count. After that it posts anyway, with the show's link for the platform that doesn't have the episode. If it's not on cowsay.show, it posts nothing.
- **Only new episodes:** `publish.sh` starts it when the post isn't in git yet. A fix to an old post isn't announced.
- **Links by hand:** `-a` (Share → Copy Link in Apple Podcasts) and `-s` (Spotify) skip that platform's check; tracking parameters are dropped. Only one run per episode waits at a time, so stop the one `publish.sh` started first: `pkill -f "episode-out.sh -e 666"`.
- **Once per episode:** the message's id is saved in `episode-out-<ep>.json`. To post again, delete that file.
- **Result:** a macOS notification, and `.logs/episode-out-*.log`.

## 6. Raycast integration

`format.sh`, `template-yt.sh`, `template-md.sh`, `publish.sh` and `trello.sh` carry `@raycast.*` header comments, so they can be added as Raycast Script Commands in the `cowsay-audio` package.

---

## 7. File map for one episode

All files below are in `$COWSAY_DIR/<ep>/`, except the post copy, which goes to `_posts/`.

| File | Produced by | Consumed by |
|------|-------------|-------------|
| `live-<ep>.json` | `live.sh` | `live.sh` (reruns): date, time, the Trello list, cards, subjects, title, and the id and link of the YouTube live, the Facebook and Instagram posts, the Discord message and event, both calendar events, and the cover's hash (thumbnail and Discord event image). `live-now.sh` adds the id and link of its Discord message |
| `episode-out-<ep>.json` | `episode-out.sh`: the id and link of its Discord message | `episode-out.sh` (reruns) |
| `trello-<ep>.json` (old: `trello_cards_<ep>.ssv`) | `trello.sh` | `topics.sh` |
| `youtube-offset-<ep>.txt`, `.info`, `youtube-autosubs-<ep>.*.json3` | `yt-align.sh` | `format.sh`, `youtube-update.sh` |
| `youtube-captions-<ep>.srt` | `youtube-update.sh` | YouTube |
| `stream-<ep>.json` | `stream.sh` | `episode.sh`, `find-audio.sh`, `audio.sh` (ID3 title), `template-md.sh` |
| `raw<ep>.mp3` | `audio.sh` | `transcribe.sh`, `detect-cut.sh`, `audio.sh` |
| `transcript-<ep>.raw.json` (+ `.md5`, `.provider.json`) | `transcribe.sh` | `detect-cut.sh`, `audio.sh` |
| `cut-<ep>.txt`, `cut-<ep>.info` | `detect-cut.sh` / preview override | `audio.sh`, `format.sh` |
| `end-<ep>.txt`, `end-<ep>.info` | `detect-cut.sh` / preview override | `audio.sh` |
| `raw<ep>.mp3.obs` | `audio.sh`, when the raw audio is from an OBS recording | `detect-cut.sh`, `yt-align.sh` |
| `transcript-<ep>.json`, `transcript-<ep>.txt` | `audio.sh` | `topics.sh` |
| `cropped<ep>.mp3`, `compressed<ep>.mp3` | `audio.sh` | `audio.sh` (deleted by `clean`) |
| `cow<ep>.mp3` | `audio.sh` | R2 (as `cow<ep>.mp3` or `cow<ep>-rev<n>.mp3`), `template-md.sh` |
| `$COWSAY_DIR/r2-uploads.log` (all episodes) | `audio.sh -u`, `r2-uploads.sh` | `template-md.sh`, `r2-uploads.sh` |
| `Records-<ep>.csv` | `topics.sh` (or a manual export); times moved by `audio.sh` when the cut changes | `format.sh` |
| `Records-<ep>.cut` | `topics.sh`, `audio.sh` | `audio.sh` |
| `cow<ep>.mp3.build` | `audio.sh` | `audio.sh` (reuse check), `status.sh` |
| `topics-<ep>.review.txt`, `.llm.json`, `.timed.json` | `topics.sh` | review step |
| `comments-<ep>.json`, `comments-<ep>.review.txt` | `comments.sh` | review step, `template-md.sh` |
| `topics-<ep>.txt` | `format.sh` | `template-yt.sh` |
| `topics-<ep>.md`, `chapters-<ep>.yml` | `format.sh` | `template-md.sh` |
| `youtube-<ep>.txt` | `template-yt.sh` | clipboard → YouTube/Facebook |
| `YYYY-MM-DD-<ep>.md` | `template-md.sh` | site `_posts/` → `publish.sh` |
| `_site/` (built site) | `publish.sh` (`octopod b`) | `CowsayOrg.github.io` → Cloudflare Pages |

---

## 8. Known issues

| # | Issue | Effect |
|---|-------|--------|
| 1 | `-t` does not suppress `-u` | A test run still uploads if `-u` is given |
| 2 | The older scripts log with `>` | Their logs keep only the last command's output |
| 3 | Editing a script while `episode.sh` is running | zsh reads a script while running it, so editing it mid-run can make the running copy go wrong. Edit between runs |
| 4 | Topic starts are the moment a topic is *introduced*, as Claude reads it | When the hosts lead into a topic for a while before naming it, the time can fall about 20 s either side of where a human would put the mark. Check the review step and press `e` to adjust |

---

### Don't forget to have fun ;) 🐮
