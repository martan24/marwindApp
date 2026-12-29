# Marwind – appli iPhone

Même `index.html` que le site, emballé avec Capacitor, plus le module
`@capacitor-community/background-geolocation` : la trace GPS continue écran verrouillé.
Le module `@capacitor/local-notifications` fait sonner le rappel de départ, même appli fermée.

L'alarme d'ancre est un module écrit pour Marwind (`ios/App/App/AnchorAlarmPlugin.swift`, décision dans
`AnchorLogic.swift`) : GPS, décision et son se font sans la page web, donc iPhone verrouillé et en mode silencieux.
Un son muet tourne pendant la surveillance (mode d'arrière-plan « audio ») : à justifier à Apple lors d'une
publication sur l'App Store. Tests de la décision : première ligne de `tests/main.swift`.

Le module `BoatWifi`, écrit pour Marwind (`ios/App/App/BoatWifiPlugin.swift`), reçoit l'AIS de l'appareil du bord par le
Wi-Fi du bateau, en TCP ou en UDP. Beaucoup d'appareils envoient leur UDP « à tous » (broadcast) : iOS ne le livre qu'aux
applis ayant l'autorisation `com.apple.developer.networking.multicast`, à demander à Apple avec un compte payant.
Sans elle, choisir TCP. Essai sans appareil : page Bateaux > « Voir un essai ».

Sur le Mac (Xcode installé, Node.js 24+) :

```
cd appli-iphone
npm install
npm run sync      # copie le site dans l'appli
npm run ouvrir    # ouvre Xcode
```

Dans Xcode : cible **App** > Signing & Capabilities > Team = votre identifiant Apple,
brancher l'iPhone, le choisir en haut, puis ▶.
Sur l'iPhone : Réglages > Général > VPN et gestion de l'appareil > faire confiance au développeur,
et Réglages > Marwind > Position > « Toujours ».

## Mises à jour
L'appli se met à jour toute seule : au démarrage, avec du réseau, elle compare son `APP_VERSION`
à celle du site (martan24.github.io/marwindApp, sinon raw.githubusercontent.com), télécharge
le nouvel `index.html` dans Library/NoCloud/ionic_built_snapshots et le charge (même origine :
traces et réglages conservés). Pendant une trace, une navigation ou une alarme d'ancre, elle
attend le démarrage suivant. Une réinstallation par Xcode n'est nécessaire que si on change
la partie native (modules, Info.plist, icône) ou quand le compte gratuit expire (7 jours).
Toujours augmenter `APP_VERSION` à chaque modification du site.

## Après un changement de la partie native
```
git pull
cd appli-iphone
npm install       # installe aussi le module « Préférences » (garde les comptes)
npm run sync
```
puis ▶ dans Xcode. Les comptes sont gardés dans les Préférences de l'iPhone :
ils ne disparaissent plus, sauf si on supprime l'appli de l'iPhone.
