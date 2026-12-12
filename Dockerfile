# Ambiente di build per Obsidian-to-LaTeX (Pandoc + LuaLaTeX + Mermaid).
# Uso: vedi la sezione "Docker" del README.
#
# NOTA: questo Dockerfile NON e' stato testato end-to-end dall'autore del commit
# (nel sandbox in cui e' stato scritto Docker Hub, NodeSource e il download di
# Chrome erano bloccati). Le dipendenze sono invece state verificate singolarmente.
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    PUPPETEER_CACHE_DIR=/opt/puppeteer

# TeX Live (set minimo che ha compilato il progetto), font di ripiego richiesti
# dalla classe, librerie di Chrome, strumenti di base.
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg file perl ffmpeg latexmk \
      python3-pip python3-venv \
      texlive-luatex texlive-latex-recommended texlive-latex-extra \
      texlive-fonts-recommended texlive-pictures texlive-science \
      texlive-plain-generic texlive-lang-italian \
      texlive-bibtex-extra biber \
      fonts-lmodern fonts-noto-core fonts-noto-cjk fonts-dejavu-core \
      libnss3 libatk1.0-0t64 libatk-bridge2.0-0t64 libcups2t64 libdrm2 \
      libxkbcommon0 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libgbm1 \
      libasound2t64 libpango-1.0-0 libcairo2 \
 && rm -rf /var/lib/apt/lists/*

# Pandoc recente: quello di Ubuntu 24.04 (3.1.3) non ha --syntax-highlighting.
# pypandoc_binary 1.17 include Pandoc 3.9.
RUN pip install --no-cache-dir --break-system-packages pypandoc_binary==1.17 \
 && ln -s "$(python3 -c 'import pypandoc,os;print(os.path.join(os.path.dirname(pypandoc.__file__),"files","pandoc"))')" /usr/local/bin/pandoc \
 && pandoc --version | head -1

# Node.js 22 (richiesto da mermaid-cli 12).
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
 && apt-get install -y --no-install-recommends nodejs \
 && rm -rf /var/lib/apt/lists/* \
 && node --version

# mermaid-cli + il browser scaricato da Puppeteer (installato fuori dal progetto,
# l'entrypoint lo collega in build/node_modules).
COPY build/package.json build/package-lock.json /opt/ub/
RUN cd /opt/ub && npm ci --no-audit --no-fund

# Come root Chrome richiede --no-sandbox: lo aggiunge un wrapper, cosi'
# mermaid.sty non va modificato.
RUN printf '%s\n' '#!/bin/sh' \
      'chrome=$(find /opt/puppeteer -type f \( -name chrome-headless-shell -o -name chrome \) | head -n 1)' \
      'exec "$chrome" --no-sandbox --disable-setuid-sandbox --disable-dev-shm-usage "$@"' \
      > /usr/local/bin/chrome-nosandbox \
 && chmod +x /usr/local/bin/chrome-nosandbox \
 && test -n "$(find /opt/puppeteer -type f \( -name chrome-headless-shell -o -name chrome \) | head -n 1)"
ENV PUPPETEER_EXECUTABLE_PATH=/usr/local/bin/chrome-nosandbox

COPY docker/entrypoint.sh /usr/local/bin/ub-entrypoint
RUN chmod +x /usr/local/bin/ub-entrypoint

# Il progetto (main.tex, fonts/, Images/, sources/, build/, .env) va montato in /work.
WORKDIR /work
ENTRYPOINT ["ub-entrypoint"]
CMD ["bash", "build/build.sh"]
