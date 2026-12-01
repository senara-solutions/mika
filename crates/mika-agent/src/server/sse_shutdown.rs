//! Attacher un flux SSE au signal d'arrêt gracieux (mika#3194, vol 1/2).
//!
//! ## Le défaut, mesuré le 2026-11-29 à 17:14Z
//!
//! Un `rc-service mika-spirit restart` nu, moteur vide, cinq TUI de la boucle
//! connectées. Le moteur écrit `received SIGTERM, shutting down...` puis
//! `engine wedge watchdog stopped (graceful shutdown)`, et **jamais**
//! `server shut down cleanly`. Cinq secondes plus tard le superviseur OpenRC
//! abandonne — son défaut est `SIGTERM/5`, sans `SIGKILL` — le `restart`
//! démarre un second moteur sur le même port, et le premier reste vivant, de
//! parent 1, sans port d'écoute et sans une ligne de journal, jusqu'à un
//! `SIGKILL` manuel cinq minutes plus tard. Les cinq arrêts précédents, qui
//! passaient par la cible `restart` du méta-dépôt — laquelle **arrête d'abord
//! les TUI** — écrivent tous `server shut down cleanly` en moins de 100 ms.
//!
//! ## La cause
//!
//! `axum::serve(...).with_graceful_shutdown(...)` attend la fin de **chaque**
//! connexion avant de rendre la main (axum 0.8.9, `serve/mod.rs:303` :
//! `close_tx.closed().await`). Un flux SSE bâti sur un `BroadcastStream` ne
//! rend `None` que lorsque **tous** les émetteurs du canal disparaissent ; or
//! l'émetteur de `tasks/stream` et celui de `permissions/stream` vivent dans
//! l'`AppState`, dont l'`Arc` est cloné dans le `Router` que `serve` tient. Il
//! n'en disparaît donc aucun. Le `KeepAlive` écrit périodiquement, donc le
//! client ne raccroche pas non plus : le corps de la réponse ne finit jamais.
//!
//! La fermeture gracieuse annulait déjà trois `CancellationToken` frères
//! (ticks KG, file webhook, cadence manager), mais **aucun n'était visible
//! depuis un handler HTTP**. C'était le trou, et il était structurel.
//!
//! ## Le levier
//!
//! `AppState` porte un champ [`crate::server::state::AppState::sse_shutdown`],
//! alimenté en jeton d'**enfant** de `kg_shutdown_token`. La propagation parent
//! → enfant fait que `kg_shutdown_token.cancel()` — déjà la première
//! instruction de la fermeture gracieuse — annule le jeton des flux sans
//! qu'une ligne de plus soit écrite dans la closure. Un quatrième frère aurait
//! demandé un quatrième `cancel()`, et un quatrième endroit où l'oublier.
//!
//! Chaque site de flux passe son flux par [`until_shutdown`], qui le termine à
//! l'annulation.
//!
//! ## Ce que ce vol ne garantit PAS
//!
//! Terminer le flux termine le *corps* de la réponse ; le reste est à hyper,
//! qui doit encore écrire la terminaison du corps *chunked* sur le socket. Un
//! pair qui a cessé de lire et dont la fenêtre TCP est pleine peut faire pendre
//! cette dernière écriture. Le cas mesuré n'est pas celui-là — une TUI lit en
//! continu, c'est ce qui la rend sujette au `KeepAlive` — mais aucune propriété
//! de ce vol ne l'exclut. **L'échéance d'arrêt (AC3) et la lisibilité de la
//! dernière ligne du processus (AC4) sont le vol 2** de mika#3194.

use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll};

use tokio_stream::Stream;
use tokio_util::sync::{CancellationToken, WaitForCancellationFutureOwned};

/// Le flux de [`until_shutdown`] : `S` jusqu'à l'annulation du jeton.
///
/// **Écrit à la main, et ce n'est pas un choix de style.** Le combinateur
/// attendu ici serait `StreamExt::take_until`, mais il appartient à
/// `futures-util` : `tokio_stream::StreamExt` ne le porte pas (tokio-stream
/// 0.1.19, `src/stream_ext/` — vingt-trois combinateurs, aucun `take_until`), et
/// `futures-util` n'est pas une dépendance de `mika-agent`. L'alternative était
/// d'en ajouter une pour trente lignes ; celle-ci rend en échange la propriété
/// porteuse ci-dessous **lisible dans notre propre source** au lieu d'être
/// supposée d'une caisse tierce.
///
/// Les deux champs sont des `Pin<Box<_>>`, donc `UntilShutdown<S>` est `Unpin`
/// quel que soit `S` : aucun `unsafe`, aucune projection de `Pin`, et surtout
/// **aucune borne `S: Unpin`** — qui aurait fait de la « pinnabilité » du flux
/// une condition à vérifier aux sept sites, et à chaque site futur. Le coût est
/// deux allocations par connexion SSE, soit une par TUI de la boucle.
pub(crate) struct UntilShutdown<S> {
    stream: Pin<Box<S>>,
    cancelled: Pin<Box<WaitForCancellationFutureOwned>>,
    /// Vrai dès que `None` a été rendu, pour ne plus sonder ni le future ni le
    /// flux après terminaison (un `Stream` peut être re-sondé après `None`).
    termine: bool,
}

impl<S> Stream for UntilShutdown<S>
where
    S: Stream,
{
    type Item = S::Item;

    fn poll_next(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<S::Item>> {
        let moi = self.get_mut();

        if moi.termine {
            return Poll::Ready(None);
        }

        // Le future d'abord, inconditionnellement. C'est LA propriété porteuse :
        // le sondage est ce qui enregistre le réveil sur le jeton. Un flux
        // inactif — `BroadcastStream` sur moteur vide, zéro trame, exactement le
        // cas mesuré le 29/11 — ne rend jamais la main au-delà de `Pending`, donc
        // s'il était sondé le premier le jeton ne serait jamais réveillé et ce
        // module ne servirait à rien précisément là où on l'attend.
        if moi.cancelled.as_mut().poll(cx).is_ready() {
            moi.termine = true;
            return Poll::Ready(None);
        }

        match moi.stream.as_mut().poll_next(cx) {
            // Le `None` du flux sous-jacent est relayé tel quel : un flux qui
            // terminait déjà seul (le `tokio_stream::once` d'`a2a.rs §
            // tasks/resubscribe`) garde son comportement au bit près.
            Poll::Ready(None) => {
                moi.termine = true;
                Poll::Ready(None)
            }
            autre => autre,
        }
    }

    fn size_hint(&self) -> (usize, Option<usize>) {
        // La borne basse tombe à zéro : l'annulation peut couper avant la
        // première trame. La borne haute du flux sous-jacent reste valide.
        (0, self.stream.size_hint().1)
    }
}

/// Termine `stream` quand `token` est annulé.
///
/// Le combinateur unique par lequel passe **tout** flux SSE du serveur. Le
/// `clone()` du jeton est ce qui rend le flux `'static` : un flux SSE survit au
/// handler qui l'a construit, donc il ne peut pas emprunter l'`AppState`.
///
/// Le type de retour est concret plutôt qu'un `impl Stream`, donc il **ne nomme
/// pas l'erreur du flux** : `Sse::new` exige `S: Stream<Item = Result<Event, E>>`
/// et `E` diffère d'un site à l'autre (`Infallible` partout, mais écrit de trois
/// manières) ; `Item = S::Item` les couvre toutes. Un `impl Trait` aurait en
/// prime demandé un `+ use<S>` : en édition 2024 un `impl Trait` en position de
/// retour capture toutes les durées de vie en portée, donc celle, anonyme, de
/// `token` — ce qui rendrait le flux emprunté et `Sse::new` inatteignable.
///
/// L'ordre de sondage et le relais de `None` sont documentés et commentés au
/// site, dans [`UntilShutdown::poll_next`] ; le premier est mesuré par
/// `mika3194_un_flux_inactif_termine_a_lannulation`.
pub(crate) fn until_shutdown<S>(stream: S, token: &CancellationToken) -> UntilShutdown<S>
where
    S: Stream,
{
    UntilShutdown {
        stream: Box::pin(stream),
        cancelled: Box::pin(token.clone().cancelled_owned()),
        termine: false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::source_scan::{production_files, strip_comment_lines};
    use tokio_stream::StreamExt as _;

    // ── La garde structurelle d'AC2 ───────────────────────────────────────
    //
    // AC2 demande que *chaque autre flux SSE du serveur* soit relié au même
    // signal. Six tests de bout en bout — un par route, chacun avec son
    // écouteur, son client et son authentification — coûteraient ≈ 400 lignes
    // et ne diraient rien du **huitième** flux, celui qu'un ticket futur
    // ajoutera. Un scan de source le dit pour tous, présents et futurs.
    //
    // Les trois constantes et le scan vivent dans ce `mod tests` et non à
    // portée de module, pour une raison qui n'est pas de style : la garde se
    // scanne elle-même, et `production_half` coupe le module de test. Un
    // `const AIGUILLE: &str = "Sse::new("` écrit en production ferait de ce
    // fichier son propre faux positif.

    /// Le préfixe de chemin que la garde retient, relatif à `src/`.
    ///
    /// **Constante nommée et non littéral en ligne** (risque R1 du plan) : tous
    /// les flux SSE du serveur vivent sous ce répertoire aujourd'hui, donc
    /// élargir la garde est une ligne à changer et non une structure à refaire.
    /// Un scan sur tout le crate verrait les `Sse` d'un futur *client*, où la
    /// notion d'arrêt serveur n'a pas de sens — ce risque résiduel est accepté.
    const PREFIXE_SERVEUR: &str = "server/";

    /// L'aiguille : la **forme écrite au site**, jamais le type du flux.
    ///
    /// C'est ce qui rend le prédicat décidable par un scan, et aussi ce qui le
    /// rend lisible au `grep`. La forme qualifiée `sse::Sse::new(` de
    /// `investigate.rs` contient cette sous-chaîne, donc elle est couverte sans
    /// seconde aiguille.
    const SITE_SSE: &str = "Sse::new(";

    /// Ce qui doit suivre immédiatement.
    const COMBINATEUR: &str = "until_shutdown(";

    /// Sites `Sse::new(` dispensés du combinateur.
    ///
    /// **Livrée vide** : les sept sites de `src/server/` passent par
    /// [`until_shutdown`] dans le même vol que cette garde, y compris le
    /// `tokio_stream::once` d'`a2a.rs` qui terminait déjà seul — ce n'est pas
    /// du zèle, c'est ce qui permet de livrer la garde avec une allowlist vide,
    /// et une exception nommée coûterait plus de lignes que le
    /// `until_shutdown(` qu'elle dispenserait d'écrire.
    ///
    /// Une entrée ici nomme le fichier, la ligne, la raison, et son ticket de
    /// suivi. Elle est une régression délibérée, pas une tolérance : c'est la
    /// forme que le dépôt impose depuis mika#2309 — le prédicat sur la forme du
    /// site, jamais une liste de valeurs tolérées.
    const SITES_SSE_EXEMPTES: &[&str] = &[];

    /// Les sites `Sse::new(` **nus** des fichiers fournis, en `(chemin, ligne)`.
    ///
    /// Fonction pure sur ses entrées plutôt que scan direct de l'arbre : c'est
    /// ce qui permet au contrôle négatif de lui servir une entrée fabriquée.
    /// Sans ce contrôle, un scan vert sur un dépôt propre ne prouverait rien —
    /// il pourrait être aveugle.
    ///
    /// Les commentaires sont retirés d'abord (la prose *sur* `Sse::new` n'est
    /// pas un site — le motif du Signal S de mika#2050, et ce fichier-ci en
    /// porte plusieurs paragraphes). On rend le **texte de la ligne** et non
    /// son numéro : le dépouillement décale les numéros, et le texte est ce qui
    /// se retrouve au `grep`.
    fn sites_nus(fichiers: &[(String, String)]) -> Vec<(String, String)> {
        let mut nus = Vec::new();
        for (chemin, contenu) in fichiers {
            if !chemin.starts_with(PREFIXE_SERVEUR) {
                continue;
            }
            for ligne in strip_comment_lines(contenu).lines() {
                for (at, _) in ligne.match_indices(SITE_SSE) {
                    if !ligne[at + SITE_SSE.len()..].starts_with(COMBINATEUR) {
                        nus.push((chemin.clone(), ligne.trim().to_string()));
                    }
                }
            }
        }
        nus.retain(|(chemin, _)| !SITES_SSE_EXEMPTES.contains(&chemin.as_str()));
        nus
    }

    /// **AC2** — tout flux SSE du serveur passe par le combinateur.
    ///
    /// Rouge sur `main` : les sept sites y sont nus. Vert à la fin du commit 2
    /// de ce vol, et pour tout flux qu'un ticket futur ajoutera.
    #[test]
    fn mika3194_tout_flux_sse_passe_par_le_combinateur() {
        let nus = sites_nus(&production_files());
        assert!(
            nus.is_empty(),
            "un flux SSE du serveur ne consulte pas le signal d'arrêt : un client \
             qui le garde ouvert retient le processus entier (mika#3194). Route \
             chaque site par `until_shutdown(..., &state.sse_shutdown)`. Sites nus : \
             {nus:#?}"
        );
    }

    /// Le contrôle négatif de la garde ci-dessus.
    ///
    /// Un détecteur vert sur un arbre propre ne dit pas qu'il voit. Celui-ci
    /// reçoit un site nu fabriqué et doit le rapporter ; il reçoit aussi un
    /// site conforme, un site hors `src/server/` et une *prose* portant
    /// l'aiguille, et ne doit en rapporter aucun.
    #[test]
    fn mika3194_le_scan_rougit_sur_un_site_nu() {
        let nu = sites_nus(&[(
            "server/faux.rs".to_string(),
            "    Sse::new(stream).keep_alive(KeepAlive::default())\n".to_string(),
        )]);
        assert_eq!(
            nu.len(),
            1,
            "le scan ne voit pas un site nu fabriqué — la garde est décorative : {nu:#?}"
        );

        let conforme = sites_nus(&[(
            "server/faux.rs".to_string(),
            "    Sse::new(until_shutdown(stream, &state.sse_shutdown))\n".to_string(),
        )]);
        assert!(
            conforme.is_empty(),
            "un site conforme est accusé : {conforme:#?}"
        );

        let hors_serveur = sites_nus(&[(
            "tools/faux.rs".to_string(),
            "    Sse::new(stream)\n".to_string(),
        )]);
        assert!(
            hors_serveur.is_empty(),
            "le filtre de chemin ne tient pas : {hors_serveur:#?}"
        );

        let prose = sites_nus(&[(
            "server/faux.rs".to_string(),
            "    // Les sites `Sse::new(stream)` nus retiennent l'arrêt.\n".to_string(),
        )]);
        assert!(
            prose.is_empty(),
            "la prose décrivant l'aiguille est prise pour un site (motif mika#2050) : {prose:#?}"
        );
    }

    /// L'allowlist est livrée vide, et son vide est asserté.
    ///
    /// Il n'existe aucune violation préexistante à excuser, donc toute entrée
    /// future est une régression délibérée qui doit porter son ticket. La garde
    /// le dit au lieu de l'absorber.
    #[test]
    fn mika3194_lallowlist_des_sites_sse_est_vide() {
        assert!(
            SITES_SSE_EXEMPTES.is_empty(),
            "une exception au combinateur a été posée : {SITES_SSE_EXEMPTES:?}. Elle doit \
             nommer le fichier, la ligne, la raison et son ticket de suivi — et ce test \
             est ce qui l'empêche d'être silencieuse."
        );
    }

    /// Le contrat de [`until_shutdown`] sur le cas mesuré : un flux **inactif**
    /// est bien réveillé par l'annulation.
    ///
    /// Le 29/11 le moteur était vide — zéro trame sur le canal. Un combinateur
    /// qui ne sonderait le future qu'après une trame du flux serait vert sur un
    /// flux bavard et inerte sur le cas réel.
    #[tokio::test]
    async fn mika3194_un_flux_inactif_termine_a_lannulation() {
        let token = CancellationToken::new();
        // Un canal dont l'émetteur est gardé vivant : c'est la forme de
        // `tasks/stream`, dont l'émetteur vit dans l'`AppState`.
        let (tx, rx) = tokio::sync::broadcast::channel::<u8>(4);
        let flux = tokio_stream::wrappers::BroadcastStream::new(rx);
        let mut flux = until_shutdown(flux, &token);

        token.cancel();
        assert!(
            tokio::time::timeout(std::time::Duration::from_secs(3), flux.next())
                .await
                .expect("le flux doit terminer à l'annulation, pas pendre")
                .is_none(),
            "le flux rend une trame au lieu de terminer"
        );
        drop(tx);
    }

    /// Le contrôle positif du relais : sans annulation, le combinateur est
    /// transparent — les trames passent, puis le `None` du flux sous-jacent.
    ///
    /// Sans ce test, `mika3194_un_flux_inactif_termine_a_lannulation` resterait
    /// vert sur un combinateur qui terminerait **tout** flux immédiatement.
    #[tokio::test]
    async fn mika3194_sans_annulation_le_combinateur_est_transparent() {
        let token = CancellationToken::new();
        let flux = tokio_stream::iter([1_u8, 2, 3]);
        let mut flux = until_shutdown(flux, &token);

        assert_eq!(flux.next().await, Some(1), "la première trame est perdue");
        assert_eq!(flux.next().await, Some(2));
        assert_eq!(flux.next().await, Some(3));
        assert_eq!(
            flux.next().await,
            None,
            "le `None` du flux sous-jacent n'est pas relayé — un flux qui \
             terminait seul ne terminerait plus (risque R2 du plan)"
        );
    }
}
