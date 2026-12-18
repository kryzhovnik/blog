.PHONY: start build install clean deploy og-background og-compress

start:
	bundle exec jekyll serve
drafts:
	bundle exec jekyll serve --drafts
build:
	bundle exec jekyll build
	@$(MAKE) --no-print-directory og-compress

install:
	bundle install

clean:
	rm -rf _site .jekyll-cache

deploy:
	git push

og-background:
	@mkdir -p assets/images/og-backgrounds
	@SUFFIX=$$(openssl rand -hex 2); \
	SEED=$$RANDOM; \
	warpgrad -W 1200 -H 600 \
		--colors 'b9d7da;a5c8ca;f6eddc' \
		-w 15 -s 300 -t simplex -p random -n 25 \
		--seed $$SEED -f png \
		-o assets/images/og-backgrounds/bg-$$SUFFIX.png 2>/dev/null; \
	echo "Add to post front matter:"; \
	echo ""; \
	echo "og_image:"; \
	echo "  canvas:"; \
	echo "    background_image: \"/assets/images/og-backgrounds/bg-$$SUFFIX.png\""

# The plugin writes full-color PNGs; the grain in the background makes them ~1 MB.
# Quantize each card once: palette PNGs are already done and are skipped.
og-compress:
	@for f in assets/images/og/posts/*.png; do \
		if file "$$f" | grep -q 'RGB'; then \
			pngquant --quality 70-90 --skip-if-larger --strip --force --ext .png "$$f" && echo "compressed $$f"; \
		fi; \
	done
