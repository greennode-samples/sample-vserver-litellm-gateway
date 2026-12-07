"""Call the gateway with the OpenAI SDK — the only thing that changes is the base URL.

    pip install openai
    export LITELLM_API_KEY=sk-...            # a virtual key, not the master key
    python examples/openai_sdk.py
"""

import os

from openai import OpenAI

client = OpenAI(
    base_url=os.environ.get("LITELLM_BASE_URL", "http://127.0.0.1:4000") + "/v1",
    api_key=os.environ["LITELLM_API_KEY"],
)

completion = client.chat.completions.create(
    model="qwen/qwen3.8-flash",
    messages=[
        {"role": "system", "content": "You are a concise assistant."},
        {"role": "user", "content": "Explain what a LiteLLM gateway does in one sentence."},
    ],
    temperature=0.2,
)
print(completion.choices[0].message.content)

embeddings = client.embeddings.create(model="baai/bge-m3", input=["GreenNode", "vServer"])
print(f"{len(embeddings.data)} vectors of {len(embeddings.data[0].embedding)} dimensions")
