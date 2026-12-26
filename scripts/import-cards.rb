#!/usr/bin/env ruby
# Transcribe photos of handwritten recipe cards and import them as recipes.
#
#   ruby scripts/import-cards.rb [options] <folder or photos...>
#
# Photos are read in filename order. Blank sides are ignored, and a written side
# that carries on from the one before it is joined to it, so blank backs don't
# need to be photographed. For each recipe this writes recipes/<slug>.cook, tagged
# "needs review", and saves the card to recipes/cards/, 2000 pixels wide, plus a
# small -thumb copy. Existing recipes are never overwritten. Cards that show a
# phone number, address or email are held back, because the site is public.
#
# Working files go to card-drafts/<batch>/ (gitignored), with a review.html showing
# each card beside its transcription. Results are cached there, so an interrupted
# run can be repeated.
#
# Needs ImageMagick, CookCLI, and OPENAI_API_KEY (environment or .env).

require 'base64'
require 'cgi'
require 'date'
require 'fileutils'
require 'json'
require 'net/http'
require 'open3'
require 'optparse'
require 'yaml'

ROOT = File.expand_path('..', __dir__)
opts = { tag: "mom's recipes", model: 'gpt-6.3-astra', batch: Date.today.to_s, force: false,
         drafts_only: false, join: [], include_private: false }
OptionParser.new do |o|
  o.banner = 'Usage: import-cards.rb [options] <folder or photos...>'
  o.on('--tag TAG', "Tag for every recipe (default: #{opts[:tag]})") { |v| opts[:tag] = v }
  o.on('--model MODEL', "OpenAI model (default: #{opts[:model]})") { |v| opts[:model] = v }
  o.on('--batch NAME', 'Output folder name (default: today)') { |v| opts[:batch] = v }
  o.on('--drafts-only', 'Do not write to recipes/') { opts[:drafts_only] = true }
  o.on('--join FRONT+BACK', 'Treat two photos as one card, e.g. IMG_1+IMG_2 (repeatable)') { |v| opts[:join] << v.split('+') }
  o.on('--include-private', 'Import cards that show contact details too') { opts[:include_private] = true }
  o.on('--force', 'Ignore cached transcriptions') { opts[:force] = true }
end.parse!

photos = ARGV.flat_map { |p| File.directory?(p) ? Dir.children(p).map { |f| File.join(p, f) } : [p] }
             .select { |f| f =~ /\.(jpe?g|heic|png)\z/i }.sort_by { |f| File.basename(f) }
abort 'No photos found.' if photos.empty?
missing = photos.reject { |f| File.file?(f) }
abort "Not found: #{missing.join(', ')}" unless missing.empty?

def api_key
  return ENV['OPENAI_API_KEY'] if ENV['OPENAI_API_KEY']
  [File.join(ROOT, '.env'), File.expand_path('~/workspace/recipes/.env')].each do |f|
    next unless File.exist?(f)
    line = File.readlines(f).find { |l| l.start_with?('OPENAI_API_KEY=') }
    return line.split('=', 2)[1].strip.delete(%q("')) if line
  end
  abort 'OPENAI_API_KEY not set'
end
KEY = api_key
MODEL = opts[:model]

def object(props)
  { type: 'object', properties: props, required: props.keys.map(&:to_s), additionalProperties: false }
end
REVIEW_TAG = 'needs review'
CARDS_DIR = File.join(ROOT, 'recipes', 'cards')
STR = { type: 'string' }.freeze
NULLABLE = { type: %w[string null] }.freeze
STRINGS = { type: 'array', items: STR }.freeze

def ask(name, schema, content)
  body = { model: MODEL, messages: [{ role: 'user', content: content }],
           response_format: { type: 'json_schema', json_schema: { name: name, strict: true, schema: schema } } }
  attempt = 0
  begin
    attempt += 1
    res = Net::HTTP.start('api.openai.com', 443, use_ssl: true, read_timeout: 300) do |http|
      http.post('/v1/chat/completions', JSON.generate(body),
                'Authorization' => "Bearer #{KEY}", 'Content-Type' => 'application/json')
    end
    if res.body.include?('insufficient_quota')
      abort 'OpenAI is out of credit. Add some at https://platform.openai.com/settings/organization/billing/ ' \
            'and run this again; photos already read are saved.'
    end
    raise IOError, "HTTP #{res.code}" if res.code.to_i == 429 || res.code.to_i >= 500
  rescue IOError, SystemCallError, Timeout::Error => e
    raise if attempt >= 4
    sleep 2**attempt
    retry
  end
  data = JSON.parse(res.body)
  raise "OpenAI: #{data.dig('error', 'message')}" if data['error']
  message = data.dig('choices', 0, 'message')
  raise "No answer: #{message['refusal'] || data.dig('choices', 0, 'finish_reason')}" unless message['content']
  JSON.parse(message['content'])
end

def run!(*cmd)
  out, err, status = Open3.capture3(*cmd)
  raise "#{cmd.first} failed: #{err}" unless status.success?
  out
end

# Crop to the card (the biggest bright area). EXIF rotation is deliberately not
# applied: the phone guesses it per shot, but the raw frame is constant in a rig.
# Every profile except color is removed, so GPS never gets uploaded or published.
def crop(photo, dest)
  width, height = run!('magick', 'identify', '-format', '%w %h', "#{photo}[0]").split.map(&:to_i)
  scale = [width, height].max / 800.0
  report = run!('magick', "#{photo}[0]", '-resize', '800x800', '-colorspace', 'Gray', '-blur', '0x3',
                '-threshold', '50%', '-define', 'connected-components:verbose=true',
                '-define', 'connected-components:area-threshold=2000', '-connected-components', '8', 'null:')
  boxes = report.scan(/^\s*\d+: (\d+)x(\d+)\+(\d+)\+(\d+) \S+ (\d+) (?:s?rgb|gray)a?\((\d+)/i).map { |m| m.map(&:to_i) }
  card = boxes.select { |b| b[5] > 128 }.max_by { |b| b[4] }
  args = []
  if card && (0.1..0.85).cover?(card[0] * card[1] * scale * scale / (width * height))
    w, h, x, y = card.first(4).map { |n| (n * scale).round }
    pad = (15 * scale).round
    left = [x - pad, 0].max
    top = [y - pad, 0].max
    args = ['-crop', "#{w + 2 * pad}x#{h + 2 * pad}+#{left}+#{top}", '+repage']
  end
  run!('magick', "#{photo}[0]", *args, '+profile', '!icc,*', '-quality', '95', dest)
end

TRANSCRIBE = <<~PROMPT
  This is one side of an old handwritten recipe card. Transcribe it exactly, line by line.
  - Keep the original spelling, abbreviations, capitalisation, fractions and line breaks. Do not expand or correct anything.
  - Leave out crossed-out text, but keep whatever replaced it, in its intended place.
  - Never fill in a quantity that isn't written. If a word or number can't be read with confidence,
    write your best reading followed by [?], and explain it in "uncertain".
  - Teaspoon and tablespoon abbreviations are easily confused. Unless the letters clearly show which one it is,
    mark it [?] and say so in "uncertain", even if one is more likely for that ingredient.
  - List each uncertain item once, as a short note naming the recipe line it is on.
  - Ignore stains, show-through, printed rules and anything outside the card.
  - blank: true if there is no writing on this side.
  - turn: how the photo must be turned for the recipe text to read upright: "none", "clockwise" (the text now
    runs from bottom to top), "counterclockwise" (it runs from top to bottom), or "half" (it is upside down).
    If text runs in several directions, go by the recipe itself, not a title or note.
  - title_upside_down: true if the first title or line of handwriting is upside down in the photo.
  - private: any phone numbers, street addresses or email addresses on this side. Empty if none.
  - starts_recipe: true if this side begins with a recipe title; false if it carries on from another side.
PROMPT
SIDE = object(blank: { type: 'boolean' }, turn: { type: 'string', enum: %w[none clockwise counterclockwise half] },
              title_upside_down: { type: 'boolean' }, starts_recipe: { type: 'boolean' },
              text: STR, uncertain: STRINGS, private: STRINGS)

# "1½" and "1 1/2" should compare equal, and Cooklang needs the plain form.
def plain_fractions(text)
  text.gsub(/(\d) *(?=[\u00BC-\u00BE\u2150-\u215E])/, '\1 ')
      .gsub(/[\u00BC-\u00BE\u2150-\u215E]/) { |c| c.unicode_normalize(:nfkc) }.tr("\u2044", '/')
end

# Lines of the second reading that the first one doesn't have, ignoring case,
# punctuation and layout. One reading alone doesn't reliably flag its own doubts.
def differences(first, second)
  key = ->(line) { line.downcase.gsub(%r{[^a-z0-9/]}, '') }
  seen = key[first]
  second.lines.map { |l| l.strip.squeeze(' ') }.reject { |l| key[l].empty? || seen.include?(key[l]) }
        .map { |l| "A second reading of the card gave: #{l}" }
end

def convert_prompt(text, titles, tags)
  <<~PROMPT
    Convert this recipe card transcription into Cooklang. A card can hold more than one recipe; return each separately.
    But a frosting, topping, crust or sauce that goes with the main recipe on the card belongs in that same recipe,
    as its own section starting with a line such as "== Frosting ==". The back may be an unrelated recipe.
    title: as on the card, without temperatures, times or notes to self. If there is none, give a short plain
    description of the dish and say in questions that the card has no title.

    Never add information that isn't on the card: no invented steps, quantities, temperatures, times or servings.
    - body: prose paragraphs separated by blank lines, keeping the card's wording. Normal sentence case is fine,
      and obvious abbreviations may be spelled out (C = cup, BP = baking powder).
    - Ingredients inline as @name{quantity%unit}, e.g. @sugar{3/4%cup}, @eggs{2}; with no quantity, @name{} (never a unit on its own).
      Give the quantity only the first time. Cookware as #loaf pan{}. Times as ~{45%minutes}.
    - Every listed ingredient must appear. If the method never mentions one, or there is no method, list those
      ingredients in a plain opening paragraph such as "@sugar{1%cup}, @butter{1/2%cup}." Do not write a method.
    - Keep any [?] markers outside the braces, right after the item.
    - author: only a person credited on the card, otherwise null. servings: how many people it serves, if written, as a single
      number (the higher end of a range); null for yields such as one pie or 3 dozen cookies.
    - tags: one to three, chosen from: #{tags.join(', ')}
    - questions: anything ambiguous a person should check, such as a missing quantity or one amount that may
      apply to several ingredients. Leave out words marked [?], which are already noted elsewhere. Empty if none.
    - possible_duplicate: the title from this list that is probably the same dish and origin, otherwise null:
      #{titles.join('; ')}

    Transcription:
    #{text}
  PROMPT
end
RECIPES = object(recipes: { type: 'array', items: object(
  title: STR, author: NULLABLE, servings: NULLABLE, tags: STRINGS, body: STR,
  questions: STRINGS, possible_duplicate: NULLABLE
) })

# How well the card could be read, from doubts found while transcribing. Things the
# card simply leaves out (listed as questions) don't count against it.
def confidence(body, notes)
  doubts = body.scan('[?]').size
  unsure_amounts = body.scan(/\{[^}]*\d[^}]*\}\[\?\]/).size
  readings_differ = notes.any? { |n| n =~ /\AA second reading.*\d/ }
  return 'low' if unsure_amounts >= 2 || doubts >= 3
  doubts.positive? || readings_differ ? 'medium' : 'high'
end

def in_parallel(items, workers = 6)
  queue = Queue.new
  items.each_with_index { |item, i| queue << [item, i] }
  results = Array.new(items.size)
  Array.new(workers) do
    Thread.new do
      while (job = (queue.pop(true) rescue nil))
        results[job[1]] = yield job[0]
      end
    end
  end.each(&:join)
  results
end

def numbers(text)
  text.scan(%r{\d+(?:[./]\d+)?}).uniq
end

out = File.join(ROOT, 'card-drafts', opts[:batch])
sides_dir = File.join(out, 'sides')
FileUtils.mkdir_p(sides_dir)
Thread.report_on_exception = false

# 1. Read each photo on its own.
sides = in_parallel(photos) do |photo|
  name = File.basename(photo, '.*')
  image = File.join(sides_dir, "#{name}.jpg")
  cache = File.join(sides_dir, "#{name}.json")
  if opts[:force] || !File.exist?(cache)
    crop(photo, image)
    small = run!('magick', image, '-resize', '2000x2000>', '-quality', '88', 'jpg:-')
    url = "data:image/jpeg;base64,#{Base64.strict_encode64(small)}"
    content = [{ type: 'text', text: TRANSCRIBE }, { type: 'image_url', image_url: { url: url, detail: 'high' } }]
    side = ask('card_side', SIDE, content)
    second = ask('card_side', SIDE, content)
    [side, second].each { |s| s['text'] = plain_fractions(s['text']) }
    side = second if side['blank'] && !second['blank'] # never drop a side on one reading
    side['private'] |= second['private']
    side['uncertain'] += differences(side['text'], second['text'])
    # Doubts raised only by the second reading still count.
    side['uncertain'] += second['uncertain'] if side['uncertain'].empty?
    degrees = { 'clockwise' => '90', 'half' => '180', 'counterclockwise' => '270' }[side['turn']]
    run!('magick', image, '-rotate', degrees, '-quality', '95', image) if degrees && !side['blank']
    File.write(cache, JSON.pretty_generate(side))
  end
  side = JSON.parse(File.read(cache)).merge('name' => name)
  puts "#{name}: #{side['blank'] ? 'blank' : side['text'].lines.first&.strip}"
  side
end

# 2. Pair backs with fronts. A side is the back of the one just before it if it
# has no title of its own, or if it is upside down (cards get flipped over their
# long edge). A card has two sides at most, and a blank back completes one.
warnings = []
cards = []
open_card = false
sides.each do |side|
  if side['blank']
    open_card = false
    next
  end
  joined = opts[:join].any? { |a, b| b == side['name'] && cards.last&.last&.fetch('name') == a }
  if joined || (open_card && (!side['starts_recipe'] || side['title_upside_down'] || side['turn'] == 'half'))
    cards.last << side
    open_card = false
  else
    warnings << "#{side['name']} has no title and no front before it" unless side['starts_recipe']
    cards << [side]
    open_card = true
  end
end

# 3. Convert each card.
existing = Dir[File.join(ROOT, 'recipes', '*.cook')].map do |f|
  YAML.safe_load(File.read(f)[/\A---\n(.*?)\n---/m, 1].to_s, permitted_classes: [Date]) || {}
rescue Psych::Exception
  {}
end
titles = existing.map { |m| m['title'] }.compact
tags = existing.flat_map { |m| m['tags'].to_s.split(',').map(&:strip) }.reject(&:empty?).tally
               .select { |_, n| n >= 3 }.keys
Dir[File.join(out, '*.cook')].each { |f| File.delete(f) }

converted = in_parallel(cards) do |card|
  cache = File.join(sides_dir, "#{card.map { |s| s['name'] }.join('+')}.recipes.json")
  if opts[:force] || !File.exist?(cache)
    text = card.map { |s| s['text'] }.join("\n\n--- BACK OF CARD ---\n\n")
    File.write(cache, JSON.pretty_generate(ask('recipes', RECIPES, convert_prompt(text, titles, tags))))
  end
  JSON.parse(File.read(cache))['recipes']
end
imported = existing.flat_map { |m| m['card images'].to_s.split(', ') }

used = {}
rows = cards.zip(converted).map do |card, recipes|
  text = card.map { |s| s['text'] }.join("\n")
  card_images = card.map { |s| "cards/#{s['name']}.webp" }.join(', ')
  private_info = card.flat_map { |s| s['private'] }
  status = if opts[:drafts_only] then 'draft only'
           elsif card.any? { |s| imported.include?("cards/#{s['name']}.webp") } then 'already imported, left alone'
           elsif private_info.any? && !opts[:include_private] then "HELD BACK, shows contact details: #{private_info.join(', ')}"
           else 'imported'
           end
  if status == 'imported'
    FileUtils.mkdir_p(CARDS_DIR)
    card.each do |s|
      full = File.join(sides_dir, "#{s['name']}.jpg")
      # About 250 KB each, still sharp enough to read; GitHub Pages sites are limited to 1 GB.
      run!('magick', full, '-resize', '2000x2000>', '-quality', '80', File.join(CARDS_DIR, "#{s['name']}.webp"))
      run!('magick', full, '-resize', '1000x1000>', '-quality', '82', File.join(CARDS_DIR, "#{s['name']}-thumb.jpg"))
    end
  end
  drafts = recipes.map do |r|
    r['body'] = plain_fractions(r['body'])
    slug = r['title'].unicode_normalize(:nfd).gsub(/[^\x00-\x7F]/, '').downcase.delete("'").gsub(/[^a-z0-9]+/, '-').gsub(/^-|-$/, '')
    slug = 'untitled' if slug.empty?
    base = slug
    n = 1
    slug = "#{base}-#{n += 1}" while used.key?(slug) || (status == 'imported' && File.exist?(File.join(ROOT, 'recipes', "#{slug}.cook")))
    used[slug] = true
    meta = { 'title' => r['title'], 'author' => r['author'], 'servings' => r['servings'],
             'tags' => [opts[:tag], REVIEW_TAG, *r['tags']].uniq.join(', '), 'date added' => Date.today,
             'card images' => card_images }.compact
    checks = card.flat_map { |s| s['uncertain'] } + r['questions']
    extra = numbers(r['body']) - numbers(text)
    checks << "Numbers not on the card: #{extra.join(', ')}" unless extra.empty?
    checks << "May already exist as \"#{r['possible_duplicate']}\"" if r['possible_duplicate']
    checks.uniq!
    meta['confidence'] = confidence(r['body'], checks)
    meta['review notes'] = checks unless checks.empty?
    path = File.join(out, "#{slug}.cook")
    File.write(path, "#{YAML.dump(meta, line_width: -1)}---\n\n#{r['body'].strip}\n")
    _, err, parsed = Open3.capture3('cook', 'recipe', path, '--format', 'json')
    if parsed.success?
      FileUtils.cp(path, File.join(ROOT, 'recipes')) if status == 'imported'
    else
      checks << "NOT IMPORTED, Cooklang error: #{err.strip}"
    end
    { slug: slug, checks: checks, cook: File.read(path), status: parsed.success? ? status : 'FAILED' }
  end
  { card: card, drafts: drafts }
end

# 4. Review page.
h = ->(s) { CGI.escapeHTML(s.to_s) }
html = rows.map do |row|
  images = row[:card].map { |s| %(<img src="sides/#{h[s['name']]}.jpg" alt="#{h[s['name']]}"><pre>#{h[s['text']]}</pre>) }.join
  drafts = row[:drafts].map do |d|
    checks = d[:checks].map { |c| "<li>#{h[c]}</li>" }.join
    "<h2>#{h[d[:slug]]}.cook</h2><p>#{h[d[:status]]}</p>#{"<ul>#{checks}</ul>" unless checks.empty?}<pre>#{h[d[:cook]]}</pre>"
  end.join
  "<section><div>#{images}</div><div>#{drafts}</div></section>"
end.join
File.write(File.join(out, 'review.html'), <<~HTML)
  <!DOCTYPE html><meta charset="utf-8"><title>Recipe card review</title>
  <style>body{font:16px system-ui;margin:2rem;background:#faf7f2;color:#222}
  section{display:grid;grid-template-columns:1fr 1fr;gap:2rem;padding:2rem 0;border-bottom:1px solid #ccc}
  img{width:100%}pre{white-space:pre-wrap;background:#fff;padding:1rem}ul{background:#fff0c2;padding:1rem 2rem}</style>
  <h1>#{rows.sum { |r| r[:drafts].size }} drafts from #{cards.size} cards</h1>#{html}
HTML

puts "\n#{photos.size} photos, #{sides.count { |s| s['blank'] }} blank, #{cards.size} cards"
rows.each do |row|
  row[:drafts].each do |d|
    puts "  #{d[:slug]} (#{row[:card].map { |s| s['name'] }.join(' + ')}): #{d[:status]}"
    d[:checks].each { |c| puts "    - #{c}" }
  end
end
warnings.each { |w| puts "Warning: #{w}" }
puts "Review: #{File.join(out, 'review.html')}"
