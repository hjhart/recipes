# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

This is a personal recipe collection using [Cooklang](https://cooklang.org/) — a plaintext recipe markup language. Recipes are stored as `.cook` files in `recipes/`, and a static HTML site is generated into `docs/` for deployment to GitHub Pages.

## Dependencies

- **CookCLI** (`cook`) — the Cooklang CLI tool, must be installed separately
- **Ruby + Bundler** — for build and import scripts (`bundle install` to install gems)

## Common Commands

### Import a recipe from a URL
```
ruby scripts/import.rb "https://example.com/recipe-url" recipe-name
```
This runs `cook import`, adds the source URL to frontmatter, and writes `recipes/recipe-name.cook`.

If `cook import` fails to parse a site, try prefixing the URL with `cook.md/` or use the cookifies tool at `https://cook.md/cookifies/new`.

### Import a recipe from an Instagram URL

For Instagram reels or posts, use the extractor repo at `~/workspace/instagram-recipe-extractor/`:

```
cd ~/workspace/instagram-recipe-extractor
bin/extract "https://www.instagram.com/reel/..."
```

This downloads the video via yt-dlp (using saved cookies), extracts frames with ffmpeg, then calls `bin/generate_recipe` which sends the frames + caption to GPT-4o vision and writes the `.cook` file directly to `~/workspace/recipes/recipes/<slug>.cook`. The script prints the output path on success.

Two things to handle after the script runs:
1. The generated file uses `>> key: value` metadata format — convert to YAML `---` frontmatter to match this collection's style.
2. Always ensure `date added: YYYY-MM-DD` is present in the frontmatter — recipes without it sort to the bottom of the index and won't be visible.
3. No image is generated — add one from the source or generate with DALL-E as described above.

Note: `cookies.txt` may expire — if yt-dlp fails with an auth error, the user will need to re-export Instagram cookies from Firefox.

### Import photos of handwritten recipe cards
```
ruby scripts/import-cards.rb <folder or photos...>
```
Transcribes each card with OpenAI and writes `recipes/<slug>.cook`, tagged `mom's recipes` (change with `--tag`) and `needs review`. The card photo (WebP, 2000 pixels wide) and a small `-thumb.jpg` copy go in `recipes/cards/`, linked by the `card images` frontmatter field. `confidence` (`high`, `medium` or `low`) says how well the card could be read; searching the site for `low confidence` lists the iffy ones. Open questions are listed in `review notes`. When a person has checked a recipe against its card, change the `needs review` tag to `reviewed` and delete `review notes`; never do this on your own judgment. Working files and `review.html` are in `card-drafts/` (gitignored).

### Rate mom's recipes
`templates/mom.html` builds to `docs/mom.html`, a phone page for swiping through the card photos: left = no, down = don't know, right = yes, up = extra yes. Answers stay in that phone's browser until someone sends or copies the results, a text list of recipe slugs under `EXTRA YES`, `YES`, `NO`, `DON'T KNOW` and `NOT RATED`, then the local time each card came up. When given that text, record it as `mom rating: love`, `yes`, `no` or `unknown` in each recipe's frontmatter and leave unrated recipes alone. The times are for matching a voice recording of the session to recipes: subtract the recording's start time.

### Build the static site
```
./scripts/build-site.rb
```
Generates `docs/` from `recipes/*.cook` files and HTML templates in `templates/`.

### Preview locally
```
cd docs && python3 -m http.server 8000
```

### Cooklang CLI utilities
```
cook server              # Run local recipe server
cook search <term>       # Search recipes
cook shopping-list <file>.cook   # Generate ingredient list
```

## Architecture

### Recipe Format
`.cook` files use YAML frontmatter (between `---` delimiters) followed by Cooklang-formatted steps. Common frontmatter fields: `title`, `author`, `source`, `tags`, `servings`, `time required`, `cook time`, `image`.

Cooklang syntax: `@ingredient{quantity%unit}`, `#cookware{}`, `~{time%unit}`.

### Build Pipeline (`scripts/build-site.rb`)
1. Cleans and recreates `docs/`
2. For each `.cook` file: runs `cook report --template templates/recipe.html` to generate `docs/recipes/<name>.html`
3. Runs `cook recipe <file> --format json` to extract metadata for the index
4. Renders `templates/index.html` into `docs/index.html` by replacing Jinja2-style `{% for %}...{% endfor %}` blocks with generated recipe card HTML

### Templates (`templates/`)
- `recipe.html` — Jinja2 template processed by CookCLI's `cook report` command; has access to `metadata`, `ingredients`, `cookware`, and `sections` variables
- `index.html` — static HTML with a `{% for recipe_info in recipes %}...{% endfor %}` block replaced by the Ruby build script
- `styles.css` — copied verbatim to `docs/styles.css`

### Deployment
Pushing to `main` triggers a GitHub Actions workflow (`.github/workflows/deploy.yml`) that installs Ruby + CookCLI, runs `build-site.rb`, and deploys `docs/` to GitHub Pages.

## Importing a Recipe

**Important:** Never invent or reconstruct recipe content from memory. All ingredients and steps must come directly from the source URL. If the source URL cannot be fetched, skip the recipe entirely.

### Steps to import a recipe

1. Fetch the source URL to extract: title, source URL, tags, time, servings, author, notes, ingredients, and steps.
2. Convert the recipe body to **Cooklang format**:
   - Keep all ingredient names, quantities, and step wording exactly as written — do not paraphrase or change any wording.
   - Write each step as a prose paragraph (not a numbered list).
   - Mark ingredients inline using `@ingredient name{quantity%unit}` syntax. Use the exact name and quantity from the ingredient list. If a quantity has no unit (e.g. "2 eggs"), write `@eggs{2}`.
   - Mark cookware with `#item{}` (e.g. `#pressure cooker{}`).
   - Mark timers with `~{duration%unit}` (e.g. `~{15%minutes}`).
   - Do NOT include a separate "Ingredients" or "Directions" section header — ingredients are embedded inline in the steps.
   - Example: `Add @olive oil{2%tbsp} to a #skillet{} and heat over medium for ~{2%minutes}.`
3. Write frontmatter with: `title`, `source`, `tags` (comma-separated lowercase), `cook time`, `servings`, `author`, `notes`, `date added: YYYY-MM-DD` (as applicable). **`date added` is required** — recipes without it sort to the bottom of the index.
4. Find or generate an image:
   - **First**, check if the source page has an image URL and download it to `recipes/<slug>.jpg`.
   - **If no image can be found**, generate one using DALL-E 3 via the `scripts/generate-images.rb` script pattern: call the OpenAI images API (key is in `.env` as `OPENAI_API_KEY`) with a prompt like `"Professional food photography. [dish description]. Appetizing, high quality, natural lighting."`, save the result to `recipes/<slug>.jpg`, and add `ai_image: true` to the recipe's frontmatter.
   - Do NOT add an `image` field to the frontmatter — the build script auto-detects local images by matching `recipes/<slug>.<ext>` and copies them to `docs/`.
   - The `ai_image: true` frontmatter flag causes a "✨ AI image" badge to appear on the card and recipe page.
5. Always include `servings` when it can be determined.
6. Name the output file `recipes/<kebab-case-title>.cook`.
7. Show the user the result and ask for review before finalizing.
