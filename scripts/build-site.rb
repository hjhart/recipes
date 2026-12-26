#!/usr/bin/env ruby
# Build script to generate static site from Cooklang recipes

require 'json'
require 'fileutils'
require 'cgi'

# Configuration
RECIPES_DIR = 'recipes'
TEMPLATES_DIR = 'templates'
OUTPUT_DIR = 'docs'
SITE_URL = 'https://hjhart.github.io/recipes'

# Clean and create output directories
FileUtils.rm_rf(OUTPUT_DIR)
FileUtils.mkdir_p(OUTPUT_DIR)

# Copy CSS
FileUtils.cp(File.join(TEMPLATES_DIR, 'styles.css'), File.join(OUTPUT_DIR, 'styles.css'))

# Copy local recipe images
Dir.glob(File.join(RECIPES_DIR, '*.{jpg,jpeg,png,webp}')).each do |img|
  FileUtils.cp(img, File.join(OUTPUT_DIR, File.basename(img)))
end

# Copy photos of the original recipe cards (written by scripts/import-cards.rb)
cards_dir = File.join(RECIPES_DIR, 'cards')
FileUtils.cp_r(cards_dir, OUTPUT_DIR) if Dir.exist?(cards_dir)

# Find all .cook files
recipe_files = Dir.glob(File.join(RECIPES_DIR, '*.cook'))

# Generate HTML for each recipe
recipes_data = []

# When each .cook file was added to git (newest first, so the first hit wins).
# Files not yet committed fall back to "now" below.
committed_at = {}
added_time = nil
`git -C "#{RECIPES_DIR}" -c core.quotePath=false log --no-renames --diff-filter=A --format=@%ct --name-only -- .`.each_line(chomp: true) do |line|
  if line.start_with?('@')
    added_time = line[1..].to_i
  elsif !line.empty?
    committed_at[File.basename(line)] ||= added_time
  end
end

recipe_files.each do |recipe_file|
  filename = File.basename(recipe_file, '.cook')
  output_file = File.join(OUTPUT_DIR, "#{filename}.html")
  template = File.join(TEMPLATES_DIR, 'recipe.html')
  
  puts "Generating #{filename}.html..."
  
  # Use cook report to generate HTML
  raw_output = `cook report --template #{template} #{recipe_file} 2>&1`
  # Extract only the HTML content (everything from <!DOCTYPE onwards, case-insensitive)
  doctype_index = raw_output =~ /<!DOCTYPE/i
  html_output = raw_output[doctype_index..] if doctype_index

  # Get recipe metadata for index page
  json_output = `cook recipe #{recipe_file} --format json`
  recipe_data = JSON.parse(json_output)

  metadata = recipe_data['metadata']['map']

  # Derive the display title (metadata may not have a title field)
  display_title = metadata['title'] || filename.split('-').map(&:capitalize).join(' ')

  # Inject the correct title (template uses __TITLE__ placeholder when metadata.title is missing)
  html_output = html_output.gsub('__TITLE__', display_title) if html_output

  # Inject recipe image if a local image exists and it's not an AI image
  local_image_for_page = %w[jpg jpeg png webp].map { |ext| "#{filename}.#{ext}" }
                                               .find { |f| File.exist?(File.join(RECIPES_DIR, f)) }
  image_for_page = metadata['image'] || local_image_for_page
  image_html = if image_for_page && !metadata['ai_image']
    <<~IMG.strip
      <div class="mb-6 flex justify-center">
              <img src="#{image_for_page}" alt="#{display_title}"
                   loading="lazy" class="rounded-xl shadow-lg max-w-full h-auto max-h-[500px]">
            </div>
    IMG
  else
    ''
  end
  html_output = html_output.gsub('<!-- __IMAGE_HTML__ -->', image_html) if html_output

  # Show the original recipe card and anything still to be checked against it
  card_images = metadata['card images'].to_s.split(',').map(&:strip).reject(&:empty?)
  card_thumbs = card_images.map { |f| f.sub(/\.webp\z/, '-thumb.jpg') }
  card_html = +''
  unless card_images.empty?
    photos = card_images.map do |f|
      src = CGI.escapeHTML(f)
      %(<a href="#{src}" target="_blank"><img src="#{src}" alt="Original recipe card for #{CGI.escapeHTML(display_title)}" loading="lazy" class="rounded-xl shadow-lg w-full h-auto"></a>)
    end
    card_html << %(<div class="mb-12"><h2 class="text-xl font-bold mb-4 text-gray-800">Original card</h2><div class="grid md:grid-cols-2 gap-6">#{photos.join}</div></div>)
  end
  review_notes = Array(metadata['review notes'])
  unless review_notes.empty?
    items = review_notes.map { |n| "<li>#{CGI.escapeHTML(n.to_s)}</li>" }.join
    card_html << %(<div class="bg-amber-50 border border-amber-200 rounded-2xl p-6 mb-12 print:hidden"><h2 class="text-lg font-bold mb-2 text-amber-800">To check</h2><ul class="list-disc pl-5 text-amber-900 leading-7">#{items}</ul></div>)
  end
  html_output = html_output.gsub('<!-- __CARD_HTML__ -->') { card_html } if html_output

  # Inject Open Graph tags so shared links show a rich preview (e.g. in iMessage)
  og_tags = [
    %(<meta property="og:type" content="article" />),
    %(<meta property="og:title" content="#{CGI.escapeHTML(display_title)}" />),
    %(<meta property="og:url" content="#{SITE_URL}/#{filename}.html" />)
  ]
  og_tags << %(<meta property="og:description" content="#{CGI.escapeHTML(metadata['notes'].to_s)}" />) if metadata['notes']
  preview_image = image_for_page || card_thumbs.first
  if preview_image
    og_image = preview_image.start_with?('http') ? preview_image : "#{SITE_URL}/#{preview_image}"
    og_tags << %(<meta property="og:image" content="#{CGI.escapeHTML(og_image)}" />)
    og_tags << %(<meta name="twitter:card" content="summary_large_image" />)
  end
  html_output = html_output.gsub('<!-- __OG_TAGS__ -->', og_tags.join("\n    ")) if html_output

  File.write(output_file, html_output || '')
  
  # Use frontmatter image, or fall back to a local image file
  local_image = %w[jpg jpeg png webp].map { |ext| "#{filename}.#{ext}" }
                                     .find { |f| File.exist?(File.join(RECIPES_DIR, f)) }
  image = metadata['image'] || local_image || card_thumbs.first

  recipes_data << {
    'filename' => filename,
    'title' => metadata['title'] || filename.split('-').map(&:capitalize).join(' '),
    'author' => metadata['author'],
    'image' => image,
    'ai_image' => metadata['ai_image'],
    'card_images' => card_images,
    'servings' => metadata['servings'],
    'total_time' => metadata['cook time'] || metadata['time required'],
    'tags' => (metadata['tags'] || '').split(',').map(&:strip),
    'confidence' => metadata['confidence'],
    'date_added' => metadata['date added'],
    'committed_at' => committed_at.fetch("#{filename}.cook", Time.now.to_i),
    'type' => metadata['type'] || 'recipe'
  }
end

# Validate frontmatter
errors = []
recipes_data.each do |r|
  if r['servings'] && r['servings'].to_s =~ /\d+\s*[-–]\s*\d+/
    errors << "#{r['filename']}: servings \"#{r['servings']}\" is a range — use a single number"
  end
end
unless errors.empty?
  puts "\n❌ Frontmatter validation errors:"
  errors.each { |e| puts "   #{e}" }
  exit 1
end

# Generate index page
puts "Generating index.html..."

# Sort recipes by most recently added first; same-day recipes by when they were committed
recipes_data.sort_by! { |r| [r['date_added'].to_s, r['committed_at']] }.reverse!

# Read index template
index_template = File.read(File.join(TEMPLATES_DIR, 'index.html'))

# Simple template replacement (since we don't have Jinja2 in Ruby)
# We'll build the recipe cards HTML
recipe_cards = recipes_data.each_with_index.map do |recipe, i|
  is_idea = recipe['type'] == 'idea'
  ai_badge_html = recipe['ai_image'] ? '<span class="absolute top-2 right-2 text-xs bg-black/50 text-white px-2 py-0.5 rounded-full">✨ AI image</span>' : ''

  image_html = if recipe['image']
    overlay_color = is_idea ? 'from-teal-400/40' : 'from-orange-400/40'
    <<~IMG
      <div class="h-48 bg-gray-100 overflow-hidden relative">
          <img src="#{recipe['image']}" alt="#{CGI.escapeHTML(recipe['title'])}" loading="lazy" class="w-full h-full object-cover hover:scale-110 transition-transform duration-300">
          <div class="absolute inset-x-0 top-0 h-20 bg-gradient-to-b #{overlay_color} to-transparent pointer-events-none"></div>
          #{ai_badge_html}
      </div>
      <div class="p-5 flex-1">
    IMG
  elsif is_idea
    <<~PLACEHOLDER
      <div class="h-48 bg-gradient-to-br from-teal-400 to-cyan-500 flex items-center justify-center">
          <span class="text-7xl">💡</span>
      </div>
      <div class="p-5 flex-1">
    PLACEHOLDER
  else
    <<~PLACEHOLDER
      <div class="h-48 bg-gradient-to-br from-orange-400 to-pink-500 flex items-center justify-center">
          <span class="text-7xl">🍽️</span>
      </div>
      <div class="p-5 flex-1">
    PLACEHOLDER
  end

  idea_badge_html = is_idea ? '<span class="text-xs bg-teal-100 text-teal-700 border border-teal-200 px-2 py-0.5 rounded-full font-medium mb-2 inline-block">💡 Quick Meal</span>' : ''
  author_html = recipe['author'] ? "<p class=\"text-gray-500 text-sm italic mb-2\">by #{recipe['author']}</p>" : ""

  meta_parts = []
  meta_parts << "<span class=\"text-xs bg-orange-50 border border-orange-200 text-orange-700 px-2 py-1 rounded-full font-medium\">👥 #{recipe['servings']}</span>" if recipe['servings']
  meta_parts << "<span class=\"text-xs bg-orange-50 border border-orange-200 text-orange-700 px-2 py-1 rounded-full font-medium\">⏱️ #{recipe['total_time']}</span>" if recipe['total_time']
  meta_html = meta_parts.empty? ? "" : "<div class=\"flex flex-wrap gap-2 mb-3\">#{meta_parts.join}</div>"

  tags = recipe['tags'].reject(&:empty?)
  tags_html = tags.empty? ? "" : "<div class=\"flex flex-wrap gap-1.5\">#{tags.map { |tag| "<span class=\"text-xs bg-gradient-to-r from-yellow-100 to-orange-100 text-orange-700 px-2 py-1 rounded-full font-medium\">#{tag}</span>" }.join}</div>"

  search_text = [recipe['title'], recipe['author'], tags.join(' '), ("#{recipe['confidence']} confidence" if recipe['confidence']), (i + 1).to_s.rjust(3, '0')].compact.join(' ').downcase

  <<~HTML
    <a href="#{recipe['filename']}.html" data-search="#{CGI.escapeHTML(search_text)}" data-type="#{recipe['type']}" data-date="#{recipe['date_added'] || ''}" class="bg-white rounded-2xl shadow-lg overflow-hidden hover:shadow-xl transition-all hover:scale-[1.02] recipe-card flex flex-col">
        #{image_html.strip}
            #{idea_badge_html}
            <h2 class="font-bold text-lg text-gray-800 mb-1">#{recipe['title']}</h2>
            #{author_html}
            #{meta_html}
            #{tags_html}
        </div>
    </a>
  HTML
end.join("\n")

# Replace the template variables
index_html = index_template.gsub(/{% for recipe_info in recipes %}.*{% endfor %}/m, recipe_cards)

# Write index.html
File.write(File.join(OUTPUT_DIR, 'index.html'), index_html)

# Generate the swipe page for rating mom's recipes, in the order the cards were photographed
mom_recipes = recipes_data.select { |r| r['tags'].include?("mom's recipes") && !r['card_images'].empty? }
                          .sort_by { |r| [r['card_images'].min, r['filename']] }
                          .map { |r| { slug: r['filename'], title: r['title'], images: r['card_images'] } }
mom_html = File.read(File.join(TEMPLATES_DIR, 'mom.html'))
               .sub('__RECIPES_JSON__') { JSON.generate(mom_recipes).gsub('</', '<\\/') }
File.write(File.join(OUTPUT_DIR, 'mom.html'), mom_html)

puts "\n✅ Site generated successfully in #{OUTPUT_DIR}/"
puts "📝 Generated #{recipes_data.length} recipe pages"
puts "\nTo preview locally, run: cd #{OUTPUT_DIR} && python3 -m http.server 8000"
