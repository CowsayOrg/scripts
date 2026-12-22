#!/bin/zsh

# Paths
COWSAY_DIR="/Users/user/cowsay-show-files"
COVER=""$COWSAY_DIR"/cow-logo.png"
COWSAY_SOURCE="/Users/user/Code/Cowsay/cowsay-source/_posts/"
SITE_DIR="/Users/user/Code/Cowsay/cowsay-source/_site"
SITE_REPO="git@github.com:CowsayOrg/CowsayOrg.github.io.git"
GITHUB_CERT_PATH="/Users/user/.ssh/github"
LOCAL_ADDRESS="http://127.0.0.1:4000"
PUBLIC_ADDRESS="https://cowsay.show/"

# Audio hosting: Cloudflare R2, uploaded with rclone (credentials live in the rclone config)
R2_REMOTE="cowsay-episodes"
R2_BUCKET="cowsay-show-episodes"
PUBLIC_AUDIO_URL="https://episodes.cowsay.show"

# Transcription: providers/<TRANSCRIBE_PROVIDER>.sh
TRANSCRIBE_PROVIDER="${TRANSCRIBE_PROVIDER:-elevenlabs}"    # override per run: TRANSCRIBE_PROVIDER=youtube ./episode.sh ...
TRANSCRIBE_LANGUAGE="ron"
ELEVENLABS_MODEL="scribe_v3"

# LLM (Claude Code CLI model alias)
LLM_MODEL="opus"
NEWS_STORY_PREFIX="https://news.cowsay.show/story/"   # a story's page on the news radar: a topic's main link (format.sh)

# Intro cut detection (detect-cut.sh)
CUT_MARKERS=(cut)        # words said on air right before the show starts
CUT_SEARCH_WINDOW=600    # seconds from the start of the raw audio to search in
CUT_PAD=0.3              # seconds of silence kept before the first word
CUT_DEFAULT=10           # fallback offset when nothing is detected

# Where the episode ends (detect-cut.sh): right after the sign-off
END_MARKERS=("vă iubește")   # the last of these said ends the episode. Not "văcuța": it's transcribed in too many ways
END_SEARCH_WINDOW=1200       # seconds from the end of the raw audio to search in
END_PAD=1                    # seconds kept after the marker (less if someone speaks sooner)

# Transcript granularity for the LLM: one [HH:MM:SS] line per this many seconds
TRANSCRIPT_BLOCK=10

# Episode lookup: title and stream from YouTube, audio from disk (stream.sh, find-audio.sh, unpublished.sh)
YOUTUBE_CHANNEL_STREAMS="https://www.youtube.com/@cowsay/streams"
STREAM_SEARCH_DEPTH=150        # latest streams to look at (two per episode: normal and vertical 📱)
AUDIO_SEARCH_DIRS=("$HOME/Downloads")
AUDIO_DURATION_TOLERANCE=30    # seconds a found file may differ from the stream duration
OBS_RECORDINGS_DIR="$COWSAY_DIR/obs-recordings"   # OBS saves YYYY-MM-DD_HH-MM-SS.mp3 here (obs-recording.sh)
OBS_TAIL=600                   # seconds of an OBS recording used after the stream's end, for the sign-off
SITE_FEED_URL="https://cowsay.show/episodes.mp3.rss"

# YouTube Data API (youtube-auth.sh, youtube-update.sh, youtube-backfill.sh)
YT_CLIENT_FILE="${0:A:h}/youtube-client.json"   # OAuth "Desktop app" client from Google Cloud (gitignored)
YT_TOKEN_FILE="${0:A:h}/youtube-token.json"     # refresh token written by youtube-auth.sh (gitignored)
YT_LIVES_PLAYLIST="PL7YHNlkQJFSdJTB9fZ_DbLsUp44vxqVKr"   # "Lives"
YT_CATEGORY_ID=28                               # Science & Technology
YT_LANGUAGE="ro"
YT_BASE_TAGS=("cowsay" "cowsay show" "podcast" "tech" "știri tech" "AI" "live")
YT_CAPTION_NAME="Transcript Cowsay"             # our caption track, so reruns can find it
YT_PRE_SHOW_TITLE="Pre show"                    # format.sh: first chapter when the video isn't cut at the Intro
YT_EDIT_TOLERANCE=5                             # yt-align.sh: seconds the video's duration may change before it counts as edited
YT_ALIGN_MIN_MATCHES=30                         # yt-align.sh: words needed to trust the measured offset
SHOW_TIMEZONE="Europe/Chisinau"   # the post date is the stream's date in this time zone

# Trello (trello.sh): the board with one list per show, and links never published (private prep notes)
TRELLO_BOARD_ID="KOfBQFVg"
TRELLO_LINK_EXCLUDE=('docs\.google\.com' 'drive\.google\.com' 'chatgpt\.site' 'trello\.com' 'chatgpt\.com/(c|share|g)/' 'claude\.ai/(chat|share)/')

# Live prep (live.sh): schedules the next live on YouTube, posts it on Facebook, adds it to both calendars
LIVE_WEEKDAY=2                     # 1 = Monday ... 7 = Sunday
LIVE_TIME="11:00"
LIVE_TIMEZONE="America/Vancouver"  # the live's own clock (SHOW_TIMEZONE stays for the post dates)
LIVE_DURATION_MIN=60
LIVE_MAX_TOPICS=3                  # subjects in the title: Live <n>: A, B, C
LIVE_TITLE_FORMAT='Live {{EPISODE}}: {{SUBJECTS}}'
LIVE_TITLE_FORMAT_NO_SUBJECTS='Live {{EPISODE}}'   # when Trello has no cards yet; a rerun puts the subjects in
LIVE_TITLE_LLM=true                # Claude (claude -p) writes the subjects from the picked cards; false: the card names as they are
LIVE_TITLE_MODEL="$LLM_MODEL"
LIVE_TITLE_EXAMPLES=8              # past post titles shown to Claude for the tone
LIVE_ROOM_URL="https://cwsy.link/studio"   # redirects to live.cowsay.show/?room=live&…; change the target with: cwsy edit --url '<url>' studio
LIVE_DIRECTOR_URL="https://cwsy.link/director"   # redirects to live.cowsay.show/?director=live (the control room)
LIVE_TRELLO_URL="https://cwsy.link/trello"       # redirects to the TRELLO_BOARD_ID board
LIVE_COVER="$COWSAY_DIR/cowsay-cover-1.png"   # YouTube live thumbnail: 16:9, PNG or JPEG (over 2 MB is shrunk)
LIVE_TEMPLATES_DIR="${0:A:h}/templates"
LIVE_TEMPLATE_DESC="$LIVE_TEMPLATES_DIR/live-description.txt"        # YouTube (and {{DESCRIPTION}} in the Facebook post)
LIVE_TEMPLATE_FB="$LIVE_TEMPLATES_DIR/facebook-post.txt"
LIVE_TEMPLATE_IG="$LIVE_TEMPLATES_DIR/instagram-caption.txt"   # no clickable links on Instagram
LIVE_SHORT_SLUG="live"             # cwsy.link/live follows the next live (Instagram bio link); "" to leave it alone
LIVE_TEMPLATE_CAL_HOSTS="$LIVE_TEMPLATES_DIR/calendar-hosts.txt"
LIVE_TEMPLATE_CAL_PUBLIC="$LIVE_TEMPLATES_DIR/calendar-public.txt"
LIVE_CAL_HOSTS_TITLE='Cowsay Live {{EPISODE}}'
LIVE_CAL_PUBLIC_TITLE='🎙️ Cowsay {{TITLE}}'
# Template values: TITLE EPISODE DATE TIME (audience's, SHOW_TIMEZONE, Romanian) TOPICS DESCRIPTION ROOM_URL DIRECTOR_URL
# TRELLO_URL TRELLO_BOARD_ID YOUTUBE_URL FACEBOOK_URL (the links are empty in the description: they don't exist yet)
# LIVE_URL (cwsy.link/<LIVE_SHORT_SLUG>, or the YouTube link when LIVE_SHORT_SLUG is "")
# EPOCH (the start, for Discord's <t:EPOCH:F>, shown in each reader's own time) MENTION (DISCORD_MENTION)

# YouTube live (liveBroadcasts)
YT_LIVE_STREAM_ID=""               # empty: OBS picks the scheduled broadcast and binds its own stream (how we stream).
                                   # Only for streaming without OBS's YouTube integration: a key id from live.sh -k,
                                   # or "new" (a new key per live, printed)
YT_LIVE_PRIVACY="public"
YT_LIVE_AUTO_START=true          # goes live by itself when OBS starts sending, and ends when it stops
YT_SET_THUMBNAIL=true              # without it YouTube shows the channel banner, cropped

# Google Calendar (own login: gcal-token.json, see WORKFLOW.md "Live prep")
GCAL_HOSTS_ID="rrdq8qau8fjt41ogvcf1ovtqc8@group.calendar.google.com"    # hosts, with the room link
GCAL_PUBLIC_ID="a456u264c6ir31jqr3e46lpk7g@group.calendar.google.com"   # public "Cowsay Lives"
GCAL_TOKEN_FILE="${0:A:h}/gcal-token.json"      # gitignored
GCAL_HOSTS_REMINDER_MIN=30
GCAL_PUBLIC_REMINDER_MIN=0
# GCAL_HOSTS_GUESTS=(...)        # host emails for the hosts' event: in secrets.sh (gitignored), not here

# Facebook Page post with the YouTube link, and the Instagram post. Filled by ./facebook-auth.sh
# (FB_PAGE_TOKEN in secrets.sh; FB_APP_ID and FB_APP_SECRET there too)
FB_PAGE_ID="1413557162190020"
IG_USER_ID="17841407154905601"
FB_GRAPH_VERSION="v24.0"

# Discord: an announcement message and a scheduled event, posted by the bot (DISCORD_BOT_TOKEN in secrets.sh).
# The bot needs, in that channel: View Channel, Send Messages, Embed Links, Mention @everyone; on the server: Create Events.
DISCORD_CHANNEL_ID="706218777326649415"   # #live on cowsay.show: the announcement channel; ./live.sh -c lists the channels and roles the bot sees
DISCORD_MENTION=""                 # who the announcement pings: "" (nobody), "@everyone", or a role as "<@&role id>"
DISCORD_EVENT=true                 # also a scheduled event on the channel's server ("Interested", reminder)
LIVE_TEMPLATE_DISCORD_MSG="$LIVE_TEMPLATES_DIR/discord-message.txt"
LIVE_TEMPLATE_DISCORD_EVENT="$LIVE_TEMPLATES_DIR/discord-event.txt"

# "We're live" message (live-now.sh, started by OBS through obs-live.lua)
DISCORD_LIVE_MENTION="@everyone"   # like DISCORD_MENTION
LIVE_TEMPLATE_DISCORD_LIVE="$LIVE_TEMPLATES_DIR/discord-live.txt"   # MENTION TITLE EPISODE YOUTUBE_URL
LIVE_NOW_WAIT=600                  # seconds to wait for YouTube to go live after OBS starts streaming

# "The episode is out" message (episode-out.sh, started by publish.sh). It pings nobody
DISCORD_SERVER_ID="661128296574222337"            # cowsay.show
DISCORD_EPISODE_CHANNEL_ID="661128297286991884"   # #general
TEMPLATE_DISCORD_EPISODE="$LIVE_TEMPLATES_DIR/discord-episode.txt"   # TITLE EPISODE SITE_URL SPOTIFY_URL APPLE_URL
SPOTIFY_SHOW_ID="1XXSz2LZFhwkpt7Xcf1TfB"
APPLE_PODCAST_ID="1497427309"
APPLE_STORE="ca"                  # the Apple store episode-out.sh looks in (the show page and the lookup)
SPOTIFY_SHOW_URL="https://cwsy.link/spotify"      # linked when the episode didn't show up there in time
APPLE_SHOW_URL="https://cwsy.link/apple"
EPISODE_OUT_INTERVAL=300           # seconds between checks
EPISODE_OUT_CHECKS=72              # then post with what was found (72 x 5 minutes = 6 hours)
