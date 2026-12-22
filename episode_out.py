"""Find an episode on the podcast platforms (for episode-out.sh). Reads the fetched page from stdin.

  site <episode>     the site feed     -> "<post url>\t<title>"
  apple-page <title> Apple's show page -> the episode's link (the directory the Podcasts app reads, latest episodes)
  apple <post url>   Apple's lookup    -> the episode's link (Apple keeps our feed's guid, which is the post url)
  spotify <title>    the show's embed  -> the episode's link (the embed holds only the latest episode)

Prints nothing when the episode isn't there (yet), or when the page isn't what it should be.
"""
import json
import re
import sys
import xml.etree.ElementTree as ET


def same(text):
    return " ".join(text.split()).casefold()


def site(page, episode):
    for item in ET.fromstring(page).iter("item"):
        link = (item.findtext("link") or "").strip()
        if link.endswith(f"/{episode}.html"):
            return link + "\t" + " ".join((item.findtext("title") or "").split())


def apple_page(page, title):
    data = re.search(r'<script id=["\']?schema:show["\']?[^>]*>(.*?)</script>', page, re.S)
    for episode in json.loads(data.group(1))["workExample"]:
        if same(episode["name"]) == same(title):
            return re.sub(r"[?&]uo=\d+", "", episode["url"])


def apple(page, post_url):
    for result in json.loads(page)["results"]:
        if result.get("episodeGuid") == post_url:
            return re.sub(r"[?&]uo=\d+", "", result["trackViewUrl"])


def spotify(page, title):
    data = re.search(r'<script id="__NEXT_DATA__"[^>]*>(.*?)</script>', page, re.S)
    entity = json.loads(data.group(1))["props"]["pageProps"]["state"]["data"]["entity"]
    if entity["type"] == "episode" and same(entity["title"]) == same(title):
        return "https://open.spotify.com/episode/" + entity["id"]


if __name__ == "__main__":
    where, wanted = sys.argv[1:]
    try:
        found = {"site": site, "apple-page": apple_page, "apple": apple, "spotify": spotify}[where](sys.stdin.read(), wanted)
    except (ET.ParseError, ValueError, KeyError, TypeError, AttributeError) as e:
        sys.exit(f"{where}: unexpected answer ({type(e).__name__}: {e})")
    if found:
        print(found)
