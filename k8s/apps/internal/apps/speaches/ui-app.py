# Replaces speaches' src/speaches/ui/app.py (0.8.3) to show only the
# Speech-to-Text tab. Speaches has no setting to hide tabs. Audio Chat needs
# an LLM backend and Text-to-Speech a TTS model; this deployment has
# neither. Re-check this file against upstream when bumping the image.
import gradio as gr

from speaches.config import Config
from speaches.ui.tabs.stt import create_stt_tab


def create_gradio_demo(config: Config) -> gr.Blocks:
    with gr.Blocks(title="Speaches Playground") as demo:
        gr.Markdown("# Speaches Playground")
        gr.Markdown(
            "### For details on the parameters, see the [API Documentation](https://speaches.ai/api)"
        )

        create_stt_tab(config)

    return demo
