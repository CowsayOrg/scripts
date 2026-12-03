# Proposed, not implemented

Features that came up while building the pipeline and were left for later, with what each would need.

## YouTube

| Feature | How | What it needs |
|---------|-----|---------------|
| **Thumbnail per episode** (cover with the episode number/title) | `thumbnails.set`, 50 quota units | A generator for the image, e.g. ImageMagick on `cowsay-cover-1.png`. The channel can already set thumbnails: `live.sh` sets the plain cover on every live. |
| **Comment with the links** (site, podcast apps, Discord, Patreon) | `commentThreads.insert`, 50 units | Nothing more. The API **can't pin** a comment, so pinning stays manual. |
| **Captions on the vertical 📱 stream** | Same as the main video | Its own offset. The vertical stream starts a few seconds apart from the main one, so `yt-align.sh` would have to run against it too. |
| **Exact chapters on the vertical stream** | Same timestamps, shifted | The same per-video offset. Today it gets the main video's timestamps, which can be a few seconds off. |
| **Playlist for the vertical streams** | `playlistItems.insert` | A playlist to put them in (there's none). |

Not possible through the API at all: pinning comments, end screens, cards, monetization settings.

## Transcription

| Feature | How | What it needs |
|---------|-----|---------------|
| **Show vocabulary** | ElevenLabs gets names wrong, e.g. "Cowsay Show" becomes "Cause & Show". Fix it in the captions and the LLM input with a replacement list (`vocabulary.txt`), or with the provider's key-term option where it has one. | A list of names and terms, and a pass in `transcript.sh` |
| **Local transcription** | `providers/whisper.sh` is a stub for whisper.cpp / mlx-whisper | A local model and its output mapped to the normalized format (`providers/README.md`) |

## Other

| Feature | Notes |
|---------|-------|
| **`cowsay-live` skill** | A Claude Code skill on top of `live.sh` (like `cowsay-episode`): pick the subjects in plain words, shorten long card names for the title, write a one-line blurb per topic. `live.sh` already has the non-interactive flags it needs (`-s`, `-y`, the `live` gate). |
| **Facebook post with the cover** | `live.sh` posts a link (YouTube's preview image, which is the cover). A photo post (`/{page}/photos`) would show it bigger, but then the link is only in the text. |
| **"Episode is out" on Facebook** | `episode-out.sh` posts only on Discord. The page token already works; `fb_api` would have to move out of `live.sh` into a shared file. |
| **"Episode is out" on Instagram** | Same trigger, posted like `live.sh` does. Needs an image, and links in captions aren't clickable, so the caption would point to the bio link (today `cwsy.link/live`, the next live). |
| **Instagram story** | The API can publish stories for professional accounts (`media_type=STORIES`), e.g. on the day of the live. A link sticker can't be added through the API. |
| **R2 lock period** | `r2-uploads.sh cleanup` just tries and reports locked files. Reading the bucket's lock rule would need a token with bucket-admin rights. |
| **Episode 165 on YouTube** | It has a post on the site but no public video on the channel (neither a stream nor an upload), maybe private or deleted. The YouTube scripts can't see it. |
