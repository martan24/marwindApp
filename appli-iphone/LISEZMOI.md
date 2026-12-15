# Marwind – appli iPhone

Même `index.html` que le site, emballé avec Capacitor, plus le module
`@capacitor-community/background-geolocation` : la trace GPS continue écran verrouillé.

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
