FROM python:3.13-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py chainlit.md ./
COPY .chainlit/config.toml .chainlit/config.toml
COPY public ./public
# Chainlit writes its translations and uploads under /app at start.
RUN useradd --create-home app && chown -R app /app
USER app
EXPOSE 8000
CMD ["chainlit", "run", "app.py", "--host", "0.0.0.0", "--port", "8000", "--headless"]
