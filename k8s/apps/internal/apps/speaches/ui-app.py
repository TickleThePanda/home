# Replaces speaches' src/speaches/ui/app.py (0.8.3) to show only the
# Speech-to-Text tab. Speaches has no setting to hide tabs. Audio Chat needs
# an LLM backend and Text-to-Speech a TTS model; this deployment has
# neither. Re-check this file against upstream when bumping the image.
import gradio as gr

from speaches.config import Config
from speaches.ui.tabs.stt import create_stt_tab
from speaches.ui.utils import openai_client_from_gradio_req


def create_gradio_demo(config: Config) -> gr.Blocks:
    with gr.Blocks(title="Speaches Playground") as demo:
        gr.Markdown("# Speaches Playground")
        gr.Markdown(
            "### For details on the parameters, see the [API Documentation](https://speaches.ai/api)"
        )

        create_stt_tab(config)

        # The tab fills its model list on tab.select, which never fires when
        # it's the only tab. Fill it on page load instead, and preselect the
        # first model.
        model_dropdown = next(
            b for b in demo.blocks.values() if isinstance(b, gr.Dropdown) and b.label == "Model"
        )

        async def load_models(request: gr.Request) -> gr.Dropdown:
            client = openai_client_from_gradio_req(request, config)
            ids = [m.id for m in (await client.models.list()).data]
            return gr.Dropdown(choices=ids, value=ids[0] if ids else None, label="Model")

        demo.load(load_models, inputs=None, outputs=model_dropdown)

    return demo
