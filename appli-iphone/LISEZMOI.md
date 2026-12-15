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

## Après chaque mise à jour du site

```
git pull
cd appli-iphone
npm install       # installe aussi le module « Préférences » (garde les comptes)
npm run sync
```
puis ▶ dans Xcode. Les comptes sont gardés dans les Préférences de l'iPhone :
ils ne disparaissent plus, sauf si on supprime l'appli de l'iPhone.
