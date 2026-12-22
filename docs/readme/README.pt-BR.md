# Branchi — cliente Git gratuito e de código aberto para Windows, macOS e Linux

<p align="center">
  <a href="../../README.md">English</a> ·
  <a href="README.fa.md">فارسی</a> ·
  <a href="README.ar.md">العربية</a> ·
  <a href="README.zh-CN.md">简体中文</a> ·
  <b>Português (Brasil)</b> ·
  <a href="README.es.md">Español</a> ·
  <a href="README.ja.md">日本語</a> ·
  <a href="README.ru.md">Русский</a>
</p>

<p align="center">
  <img src="../branchi-demo.gif" width="820" alt="Demonstração do cliente Git Branchi" />
</p>

**Branchi** é um cliente Git para desktop, gratuito e de código aberto (MIT), para Windows, macOS e Linux, com núcleo em **Rust** e interface em **Flutter**. Ele cobre o trabalho do dia a dia e traz o que falta na maioria das interfaces gráficas para Git: **atualizar todos os repositórios de uma pasta de uma só vez**, **relatórios de atividade do repositório e de cada autor** e um **terminal integrado**.

Se você procura uma interface gráfica para Git ou uma alternativa ao Fork, Sourcetree, GitHub Desktop, GitKraken ou TortoiseGit, experimente o Branchi.

A interface do aplicativo está disponível em português (Brasil), inglês, persa, árabe, chinês simplificado, espanhol, japonês e russo.

## Recursos

- Histórico com branches, busca de commits e diffs arquivo por arquivo
- Branches agrupadas em pastas (`feature/`, `hotfix/`, …), com merge, rebase, criação e exclusão pelo botão direito
- Escolha exatamente os arquivos do commit, ou faça commit e push em uma só etapa
- Stashes e worktrees para trabalhar em várias branches ao mesmo tempo
- Fetch, pull e push; o pull é apenas fast-forward e nunca sobrescreve alterações sem commit
- Pull automático e programado da branch atual
- Atualização segura de todos os repositórios de uma pasta de uma só vez
- Relatórios de atividade do repositório inteiro e de cada autor, em qualquer período
- Vários repositórios abertos em abas
- Editor de código e terminal integrados
- Proxy HTTP, HTTPS ou SOCKS5, para todos os repositórios ou para cada um
- Temas claro e escuro
- Não é preciso instalar o Git separadamente para o uso diário

## Capturas de tela

<p>
  <img src="../screenshots/history.png" width="400" alt="Histórico de commits" />
  <img src="../screenshots/changes.png" width="400" alt="Alterações e commit" />
</p>
<p>
  <img src="../screenshots/folder-update.png" width="400" alt="Atualização de todos os repositórios Git de uma pasta" />
  <img src="../screenshots/report.png" width="400" alt="Relatório de atividade do repositório" />
</p>
<p>
  <img src="../screenshots/worktrees.png" width="400" alt="Worktrees e troca de branch" />
  <img src="../screenshots/stashes.png" width="400" alt="Stashes" />
</p>

## Instalação

### Windows (Scoop)

```powershell
scoop bucket add branchi https://github.com/mbpcoder/Branchi
scoop install branchi
```

Ou baixe o `branchi-setup.exe` da [versão mais recente](https://github.com/mbpcoder/Branchi/releases/latest).

### Linux (Snap)

```bash
sudo snap install branchi --classic
```

### macOS (Homebrew)

```bash
brew tap mbpcoder/branchi https://github.com/mbpcoder/Branchi
brew install --cask branchi
```

O Branchi ainda não é assinado com um Apple Developer ID. Para permitir a primeira execução, use:

```bash
xattr -dr com.apple.quarantine /Applications/Branchi.app
```

Ou baixe o `branchi-macos.dmg` da [versão mais recente](https://github.com/mbpcoder/Branchi/releases/latest).

## Mais informações

O guia completo de recursos, a compilação a partir do código-fonte, a assinatura de código e a política de privacidade estão no [README em inglês](../../README.md).

## Licença

O Branchi é distribuído sob a [licença MIT](../../LICENSE).
