# Chat with PrintRx on Windows

Install the local plugin on the PC connected to the affected printer. Use a Windows-native, locally running chat in ChatGPT Desktop. Staff can run the plugin under their normal Windows account. The package includes the signed PrintRx executable and uses .NET Framework 4.8. It needs no API key or separate MCP service.

## Install

1. Download **PrintRx-plugin.zip** and **SHA256SUMS.txt** from the [PrintRx release](https://github.com/pubino/PrintRx/releases/latest). Compare the ZIP hash from `Get-FileHash .\PrintRx-plugin.zip` with the matching checksum.
2. Extract the **entire** ZIP to a stable folder, for example `%LOCALAPPDATA%\PrintRx-chat`. The extracted root contains both `.agents` and `plugins`. Check **Properties → Digital Signatures** on `plugins\printrx\PrintRx.exe` for **Princeton University**.
3. Open the extracted root as a local project in ChatGPT Desktop, then restart the app. In **Plugins**, select the **PrintRx** marketplace and install **PrintRx**. If you have the Codex CLI, you can register the extracted folder with `codex plugin marketplace add "$env:LOCALAPPDATA\PrintRx-chat"` and install with `codex plugin add printrx@printrx-local`.
4. Start a new local chat, select **@PrintRx**, and ask “Is the spooler running, and which printer has waiting jobs?” In a managed workspace, IT may need to enable local plugins. [OpenAI local marketplace setup](https://developers.openai.com/plugins/build/plugins#install-a-local-plugin-manually)

## What to ask

| Ask PrintRx | What happens on the PC |
| --- | --- |
| “Why does my printer appear offline?” | Reads spooler state, job-history setting, queue flags, queued job count, driver and port. Chat can explain missing readings and suggest the next check. |
| “Send one test page to the USB queue.” | Windows shows the actual printer name for confirmation. For Microsoft Print to PDF, choose the output file. Chat receives stage observations. Tell it whether a page came out. |
| “Restart printing on this PC.” | Requests confirmation and runs the existing IT-delegated staff task. If access is unavailable, share the status with IT. An elevated technician uses **Diagnostics → Restart printing** to capture evidence first. |
| “Start a healthy baseline” or “Start an incident capture.” | Opens the protected PrintRx app through Windows elevation. Review the printer, paper, and onset in **Diagnostics** and click the capture button. IT must first place the signed EXE at `%ProgramFiles%\PrintRx\PrintRx.exe`. |
| “Compare my working baseline with the incident.” | Choose the baseline ZIP or case.json, then the incident. Chat receives the comparison of the latest numbered capture on each side. Use the **Compare cases** tab to choose different captures. |

Windows executes the tools locally. Tool results go into the chat for interpretation. Status uses queue identifiers and omits job titles and owners. File selection, printer names in confirmation dialogs, and PDF paths stay on the PC. Comparing cases shares the displayed evidence fields, including driver names and timestamps.

To update, close active PrintRx chats, extract the new release to a fresh folder, register that folder, and reinstall from its marketplace. To remove it, uninstall PrintRx in **Plugins**, remove the marketplace from your sources, and delete the extracted folder.
