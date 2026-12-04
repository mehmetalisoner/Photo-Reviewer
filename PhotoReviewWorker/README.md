# Photo Review GPU worker

The Mac reads Apple Photos and creates review albums. The PC runs inference over a persistent SSH connection. Each connection starts one worker under your PC login and releases it on disconnect. Previews and search phrases stay in memory on the worker. Hugging Face model weights are cached on the PC across connections.

## Windows 11 setup

1. Install a current NVIDIA driver and 64-bit Python 3.11 with the Windows Python launcher. Extract the worker ZIP on the PC and double-click **Install-Windows.cmd**. It installs in `%USERPROFILE%\PhotoReviewWorker`, creates an isolated environment, installs the CUDA 12.8 PyTorch build, and displays the GPU name. The installer downloads runtime dependencies. You choose the model weights later in the Mac app. [PyTorch packages](https://pytorch.org/get-started/previous-versions/)
2. Enable and start Windows **OpenSSH Server** and allow SSH from your Mac on your private LAN. Use the same Windows account that ran the installer. Configure that account to accept your Mac's SSH **public** key. Microsoft documents the separate authorized-keys location and permissions for administrator accounts. [Windows OpenSSH setup](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_install_firstuse) · [Key-based authentication](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_keymanagement)
3. In Mac Terminal, run `ssh your-user@your-PC-address hostname` once. Compare the host fingerprint with the PC before accepting it. Run `ssh -o BatchMode=yes your-user@your-PC-address hostname` and check that it prints the PC name without prompting. For a passphrase-protected key, load it into your SSH agent. An existing SSH config alias also works, including a custom port or identity file.
4. In Photo Review, click **Connect to GPU PC…**, enter that address or alias, select **Windows** and the model, and click **Connect & prepare model**. The app checks CUDA, measures effective Mac-to-PC transfer speed, and loads just the selected model. First use requires internet access on the PC. A synthetic image checks the model before the app reports it ready. Disconnect to change models.

Both machines can use ordinary SSH over the same LAN. If both already use Tailscale, enter the PC's tailnet IP or hostname to use SSH over that route. SCP is optional for copying the installer to the PC. [Tailscale setup](https://tailscale.com/kb/1017/install)

## Linux setup

Place the extracted folder at `~/PhotoReviewWorker` under the SSH account. With an NVIDIA driver and Python 3.11 with venv available, run `sh ~/PhotoReviewWorker/setup.sh`. Verify key-based SSH from the Mac as above and select **Linux** in the connection sheet.

## Model choices

- **Google SigLIP 2 Base 384** runs the 384-pixel image encoder on CUDA. Use **Visual search → Analyze eligible photos…** to send 384 × 384 JPEGs. Choose a date range and photo limit to upgrade a batch. The Mac stores the returned embeddings separately from existing 224-pixel results. Search uses the 384 embedding for upgraded photos, the 224 embedding for other indexed photos, and each checkpoint’s matching local text encoder. Later searches work with the PC disconnected. Workers from Photo Review 2.0 require the updated installer. [Google checkpoint](https://huggingface.co/google/siglip2-base-patch16-384)
- **Qwen3-VL-Reranker-2B** compares a search phrase with a photo and returns a relevance score. Search the existing SigLIP index on the Mac, then click **Rerank top … with Qwen**. Up to 50 initial candidates are sent in relevance order, regardless of the current date sort, using aspect-preserving previews up to 1024 pixels. The app applies the new order after the run succeeds. Changing the query clears the rerank. Unavailable previews are skipped. A new library can build the first-stage index locally while Qwen is selected. The PC only downloads Qwen for this mode. [Qwen checkpoint](https://huggingface.co/Qwen/Qwen3-VL-Reranker-2B)

The worker receives image pixels and, for Qwen, the query. Identifiers, album membership, GPS tags, and original files stay on the Mac. The worker uses SSH standard input and output. It opens no separate listening port. Closing the session stops the worker. Apple Vision category analysis continues to run locally.

## Throughput

**Connect & prepare model** sends a synthetic 1 MiB upload over the same SSH protocol as the previews and shows effective payload Mbps. This includes serialization and acknowledgement time. For an approximate transfer time in seconds, multiply total preview megabytes by eight and divide by the displayed Mbps. Allow additional time for per-photo round trips, iCloud fetches, JPEG encoding, inference, and saving results. For your own end-to-end timing, use a count-limited analysis batch. Cached Google embeddings support subsequent searches without retransferring those photos.
