//! User-facing strings from Rust (tray menu, errors, sign-in pages). English is the key; Brazilian
//! Portuguese is used when the system language is Portuguese. The webview has its own table in
//! `frontend/i18n.ts` and follows the same `locale()`.

use std::collections::HashMap;
use std::sync::LazyLock;

static PORTUGUESE: LazyLock<bool> =
    LazyLock::new(|| sys_locale::get_locale().is_some_and(|locale| locale.to_lowercase().starts_with("pt")));

static PT_BR: LazyLock<HashMap<&'static str, &'static str>> = LazyLock::new(|| TRANSLATIONS.iter().copied().collect());

pub fn locale() -> &'static str {
    if *PORTUGUESE {
        "pt-BR"
    } else {
        "en"
    }
}

/// Translates an English string. Placeholders such as `{status}` are replaced by the caller.
pub fn t(english: &str) -> String {
    if *PORTUGUESE {
        if let Some(translation) = PT_BR.get(english) {
            return (*translation).to_owned();
        }
    }
    english.to_owned()
}

const TRANSLATIONS: &[(&str, &str)] = &[
    ("Add an API key in Settings.", "Adicione uma chave de API nas Configurações."),
    ("A development build does not update itself.", "Uma versão de desenvolvimento não se atualiza sozinha."),
    (
        "Automatic updates are not available on Windows yet. Download new versions from feather.rxmos.dev.",
        "As atualizações automáticas ainda não estão disponíveis no Windows. Baixe novas versões em feather.rxmos.dev.",
    ),
    ("Check for Updates…", "Procurar Atualizações…"),
    ("Check the email address, or leave it empty.", "Confira o endereço de e-mail ou deixe o campo vazio."),
    ("Couldn't send your feedback. Check your connection and try again.", "Não foi possível enviar seu feedback. Confira sua conexão e tente de novo."),
    ("Copied. Paste it with Ctrl+V.", "Copiado. Cole com Ctrl+V."),
    ("Copied. This session can't insert text automatically, so paste it with Ctrl+V.", "Copiado. Esta sessão não consegue inserir texto automaticamente, então cole com Ctrl+V."),
    ("Copied to clipboard.", "Copiado para a área de transferência."),
    ("Couldn't reach your Feather account. Check your connection.", "Não foi possível acessar a sua conta do Feather. Verifique sua conexão."),
    ("Couldn't save your session in secure storage.", "Não foi possível salvar sua sessão no armazenamento seguro."),
    ("Enter an API key.", "Digite uma chave de API."),
    ("Your Feather account returned an error ({status}).", "A sua conta do Feather retornou um erro ({status})."),
    ("Feather could not check for updates: {error}", "O Feather não conseguiu procurar atualizações: {error}"),
    (
        "Feather could not reach the provider. Check your connection and try again.",
        "O Feather não conseguiu acessar o provedor. Verifique sua conexão e tente novamente.",
    ),
    ("Feather could not save the credential to secure storage.", "O Feather não conseguiu salvar a credencial no armazenamento seguro."),
    (
        "Feather could not change whether it starts at login: {error}",
        "O Feather não conseguiu alterar se inicia ao ligar o computador: {error}",
    ),
    ("Feather is up to date.", "O Feather está atualizado."),
    (
        "Feather {version} is available. Install it now? Feather restarts when it finishes.",
        "O Feather {version} está disponível. Instalar agora? O Feather reinicia quando terminar.",
    ),
    (
        "Feather {version} is ready. It will be installed when you quit Feather.",
        "O Feather {version} está pronto. Ele será instalado quando você encerrar o Feather.",
    ),
    ("Install", "Instalar"),
    ("Later", "Depois"),
    ("Keep your message under 5,000 characters.", "Mantenha sua mensagem com menos de 5.000 caracteres."),
    (
        "No automatic update is available for this computer. You can get new versions from the download page.",
        "Nenhuma atualização automática está disponível para este computador. Você pode baixar novas versões na página de download.",
    ),
    ("Open ({shortcut})", "Abrir ({shortcut})"),
    ("Open Download Page", "Abrir página de download"),
    ("Quit", "Sair do Feather"),
    ("Request failed with status {status}.", "A requisição falhou com status {status}."),
    (
        "Secure credential storage is unavailable. Check that your system keyring is running.",
        "O armazenamento seguro de credenciais está indisponível. Verifique se o chaveiro do sistema está em execução.",
    ),
    ("Send Feedback", "Enviar feedback"),
    ("Send Feedback…", "Enviar feedback…"),
    ("Set a model in Settings.", "Defina um modelo nas Configurações."),
    ("Settings…", "Configurações…"),
    ("Sign in to Feather Plus in Settings.", "Entre no Feather Plus nas Configurações."),
    ("Sign-in failed", "Falha ao entrar"),
    ("Sign-in timed out. Try again.", "O login expirou. Tente novamente."),
    ("Signed in to Feather", "Você entrou no Feather"),
    ("Stopped after 1 minute. Review the text before inserting it.", "Interrompido após 1 minuto. Revise o texto antes de inseri-lo."),
    ("Feather couldn't write a reply. Try again.", "O Feather não conseguiu escrever uma resposta. Tente de novo."),
    (
        "Feather repeated the message on screen instead of writing a reply. Try again.",
        "O Feather repetiu a mensagem na tela em vez de escrever uma resposta. Tente de novo.",
    ),
    ("The base URL in Settings is not valid.", "A URL base nas Configurações não é válida."),
    ("The model declined this request.", "O modelo recusou esta solicitação."),
    (
        "The model took more than 1 minute to respond. Try again or choose a faster model in Settings.",
        "O modelo levou mais de 1 minuto para responder. Tente novamente ou escolha um modelo mais rápido nas Configurações.",
    ),
    ("The update is ready. It will be installed when you quit Feather.", "A atualização está pronta. Ela será instalada quando você encerrar o Feather."),
    (
        "This version of Feather is out of date. Update it to keep everything working.",
        "Esta versão do Feather está desatualizada. Atualize para que tudo continue funcionando.",
    ),
    ("Update", "Atualizar"),
    ("The update could not be installed: {error}", "Não foi possível instalar a atualização: {error}"),
    ("You can close this window and return to Feather.", "Você pode fechar esta janela e voltar ao Feather."),
    ("You've sent a lot of feedback today. Try again tomorrow.", "Você já enviou muitos feedbacks hoje. Tente de novo amanhã."),
    ("Your session expired. Sign in again.", "Sua sessão expirou. Entre novamente."),
    ("The provider rejected your sign-in or API key. Check it in Settings.", "O provedor recusou seu login ou sua chave de API. Confira nas Configurações."),
    ("The provider is limiting requests right now. Wait a moment and try again.", "O provedor está limitando as requisições agora. Espere um pouco e tente de novo."),
    ("The provider is having trouble right now (error {status}). Try again in a moment.", "O provedor está com problemas agora (erro {status}). Tente de novo em instantes."),
    ("The reply stopped arriving. Try again.", "A resposta parou de chegar. Tente de novo."),
    ("The reply stopped arriving and may be incomplete. Review it before inserting it.", "A resposta parou de chegar e pode estar incompleta. Revise antes de inserir."),
    ("That field takes a password, so Feather copied the reply instead of pasting it.", "Esse campo é de senha, então o Feather copiou a resposta em vez de colar."),
    ("{app} is no longer open, so Feather can't insert the reply. Copy it instead.", "{app} não está mais aberto, então o Feather não consegue inserir a resposta. Copie-a em vez disso."),
    ("A new version of Feather is being published. Try again in a few minutes.", "Uma nova versão do Feather está sendo publicada. Tente de novo em alguns minutos."),
    ("Feather could not reach the update server. Check your connection and try again.", "O Feather não conseguiu falar com o servidor de atualizações. Confira sua conexão e tente de novo."),
    ("Updates are delivered by the Microsoft Store.", "As atualizações são entregues pela Microsoft Store."),
    ("Windows disabled Feather in Task Manager > Startup. Enable it there.", "O Windows desativou o Feather em Gerenciador de Tarefas > Inicialização. Ative-o por lá."),
    ("Your organization's policy disabled Feather at login.", "A política da sua organização desativou o Feather ao ligar o computador."),
    ("Windows did not enable Feather at login.", "O Windows não ativou o Feather ao ligar o computador."),
    ("The provider rejected the request. Check the model or settings and try again.", "O provedor recusou a solicitação. Confira o modelo ou as configurações e tente de novo."),
    ("The provider account is out of credit. Check your billing with the provider.", "A conta do provedor está sem crédito. Confira a cobrança com o provedor."),
    ("The provider refused this request. Check your plan or API key in Settings.", "O provedor recusou esta solicitação. Confira seu plano ou sua chave de API nas Configurações."),
    ("You've used up this period's allowance. It resets when your plan renews.", "Você usou a cota deste período. Ela volta quando o seu plano renovar."),
    ("The provider couldn't complete the request. Try again in a moment.", "O provedor não conseguiu concluir a solicitação. Tente de novo em instantes."),
    ("The provider could not finish the reply. Try again.", "O provedor não conseguiu terminar a resposta. Tente de novo."),
];

#[cfg(test)]
mod tests {
    use super::TRANSLATIONS;

    #[test]
    fn every_translation_keeps_its_placeholders() {
        for (english, portuguese) in TRANSLATIONS {
            for placeholder in ["{status}", "{seconds}", "{shortcut}", "{version}", "{error}", "{app}"] {
                assert_eq!(english.contains(placeholder), portuguese.contains(placeholder), "{english}");
            }
        }
    }
}
