#Requires -Modules ActiveDirectory, GroupPolicy
<#
.SYNOPSIS
    Création des GPO Agrisky et de leurs liens à partir de l'onglet « GPO » du registre des matricules.

.DESCRIPTION
    Entrée : Export-AD-GPO.csv (Fichier > Télécharger > CSV sur l'onglet « GPO »)
      Colonnes : Nom, Cible, OU, Ordre, Description
        - Nom         : C_<PORTEE>_<Fonction> (ordinateur) ou U_<PORTEE>_<Fonction> (utilisateur)
        - Cible       : Ordinateur, Utilisateur ou Domaine
        - OU          : chemin de l'OU de liaison (ex. Postes/ORL/Conception) ; vide = racine du domaine
        - Ordre       : ordre du lien sur l'OU (1 = prioritaire)
        - Description : reprise dans le commentaire de la GPO

    Pour chaque ligne :
      1. création de la GPO si elle n'existe pas, avec la description en commentaire ;
      2. désactivation de la partie inutile (paramètres utilisateur pour C_, ordinateur pour U_),
         ce qui accélère l'application et évite de paramétrer au mauvais endroit ;
      3. liaison à l'OU, puis ordre du lien.

      4. pose des paramètres de la GPO (passe 2, désactivable avec -SansParametres) :
         - C_ALL_SecuriteBitLocker          : XTS-AES 256, clé de récupération sauvegardée dans l'AD
                                              (le chiffrement lui-même s'active sur chaque poste)
         - C_ALL_DurcissementPostes         : pare-feu actif sur les 3 profils, SMBv1 serveur et client
                                              coupés, GG_ADM_T2_Postes administrateurs locaux
         - C_CONCEPTION_BlocageUSB          : refus d'accès à tous les stockages amovibles
         - C_PAIEMENT_RestrictionNavigation : Edge limité au site bancaire (-SiteBanque)
         - C_PARTAGES_OuvertureSession      : ouverture de session réservée à GG_SAR_Tous et aux administrateurs
         - C_SERVEURS_AdminsLocaux          : GG_ADM_T1_Serveurs administrateurs locaux
         - U_ALL_LecteursReseau             : lecteurs perso, population, Commun et Plans, filtrés par groupe
         - U_ALL_Imprimantes                : imprimante partagée (-Imprimante)
         - U_SAR_HorairesConnexion          : non automatisée (voir avertissement du journal)
       Les paramètres sont réécrits à chaque exécution avec les mêmes valeurs : relancer le script
       remet une GPO modifiée à la main dans l'état du registre.

    Idempotent : une GPO ou un lien qui existe déjà est ignoré. Le script ne supprime ni ne délie
    jamais rien. La Default Domain Policy est ignorée.

.EXAMPLE
    .\AGRISKY-CreateGPO.ps1 -WhatIf -Verbose                              # simulation
    .\AGRISKY-CreateGPO.ps1 -Verbose                                       # création, liens et paramètres
    .\AGRISKY-CreateGPO.ps1 -SiteBanque 'www.mabanque.fr' -Verbose         # site bancaire réel
    .\AGRISKY-CreateGPO.ps1 -SansParametres -Verbose                       # GPO vides et liens seulement
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$FichierGpo = (Join-Path $PSScriptRoot 'Export-AD-GPO.csv'),
    [string]$SiteBanque = 'banque.example.fr',              # à remplacer par le domaine réel de la banque
    [string]$Imprimante = '\\ORL-SRV01\COMMUN',            # file d'impression partagée
    [hashtable]$Lecteurs = @{ Perso = 'P'; Population = 'S'; Commun = 'T'; Plans = 'R' },
    [switch]$SansParametres
)

$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory
Import-Module GroupPolicy

#region --- Journalisation ---------------------------------------------------------------------
$LogFolder = Join-Path $PSScriptRoot 'Les Logs Scripts'
$LogFile   = Join-Path $LogFolder "LogsduScript-Agrisky-CreateGPO_$(Get-Date -Format 'yyyy-MM-dd').log"
if (-not (Test-Path $LogFolder)) { New-Item -Path $LogFolder -ItemType Directory -Force -WhatIf:$false | Out-Null }

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO','SUCCESS','ERROR','WARN')][string]$Level = 'INFO'
    )
    $Prefixe = if ($WhatIfPreference) { '[SIMULATION] ' } else { '' }
    Add-Content -Path $LogFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [$Level] $Prefixe$Message" -Encoding UTF8 -WhatIf:$false
    if ($Level -in 'ERROR', 'WARN') { Write-Warning $Message } else { Write-Verbose $Message }
}
#endregion

#region --- Préparation -------------------------------------------------------------------------
if (-not (Test-Path $FichierGpo)) { throw "Fichier introuvable : $FichierGpo" }
$Lignes = @(Import-Csv -Path $FichierGpo -Delimiter ',' -Encoding UTF8 |
            Where-Object { "$($_.Nom)".Trim() })

$Domaine  = Get-ADDomain
$DomainDN = $Domaine.DistinguishedName
$DnsRoot  = $Domaine.DNSRoot
$NetBIOS  = $Domaine.NetBIOSName

# "Postes/ORL/Conception" -> "OU=Conception,OU=ORL,OU=Postes,DC=agrisky,DC=lan" ; vide -> racine du domaine
function ConvertTo-OuDN {
    param([string]$Chemin)
    $Chemin = "$Chemin".Trim().Trim('/')
    if (-not $Chemin) { return $DomainDN }
    $Parties = $Chemin.Split('/'); [array]::Reverse($Parties)
    (($Parties | ForEach-Object { "OU=$_" }) -join ',') + ",$DomainDN"
}

function Test-OuExiste {
    param([string]$DN)
    if ($DN -eq $DomainDN) { return $true }
    [bool](Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$DN'" -ErrorAction SilentlyContinue)
}

function Get-GpoParNom {
    param([string]$Nom)
    try { Get-GPO -Name $Nom } catch { $null }
}

# Ordre de traitement : par OU, puis par ordre de lien, pour que les liens soient posés dans l'ordre voulu
$Lignes = $Lignes | Sort-Object { "$($_.OU)".Trim() }, { [int]("0$($_.Ordre)".Trim()) }

$Stats = @{ GpoCreees = 0; Liens = 0; Parametrees = 0; Ignores = 0; Erreurs = 0 }
Write-Log "Début du traitement : $($Lignes.Count) lignes dans $FichierGpo" -Level INFO
#endregion

#region --- Passe 1 : création et liaison -----------------------------------------------------------------
foreach ($L in $Lignes) {
    $Nom   = $L.Nom.Trim()
    $Cible = "$($L.Cible)".Trim()
    $DN    = ConvertTo-OuDN $L.OU
    $Ordre = 0; [void][int]::TryParse("$($L.Ordre)".Trim(), [ref]$Ordre)

    if ($Nom -eq 'Default Domain Policy') { Write-Log "Default Domain Policy ignorée (créée par Windows)" -Level INFO; $Stats.Ignores++; continue }

    # Contrôle du naming (naming-agrisky.md) : C_ pour ordinateur, U_ pour utilisateur
    $Statut = switch ($Cible) {
        'Ordinateur'  { 'UserSettingsDisabled' }
        'Utilisateur' { 'ComputerSettingsDisabled' }
        default       { $null }
    }
    if ($Cible -eq 'Ordinateur'  -and -not $Nom.StartsWith('C_')) { Write-Log "GPO $Nom : cible Ordinateur mais le nom ne commence pas par C_" -Level WARN }
    if ($Cible -eq 'Utilisateur' -and -not $Nom.StartsWith('U_')) { Write-Log "GPO $Nom : cible Utilisateur mais le nom ne commence pas par U_" -Level WARN }

    if (-not (Test-OuExiste $DN) -and -not $WhatIfPreference) {
        Write-Log "GPO $Nom ignorée : OU de liaison absente ($DN), lancer d'abord le script de structure AD" -Level ERROR; $Stats.Erreurs++; continue
    }

    # 1. Création
    $Gpo = Get-GpoParNom $Nom
    if ($Gpo) {
        Write-Log "GPO $Nom existe déjà" -Level INFO; $Stats.Ignores++
    }
    elseif ($PSCmdlet.ShouldProcess($Nom, 'Créer la GPO')) {
        try {
            $Gpo = New-GPO -Name $Nom -Comment "$($L.Description)".Trim()
            Write-Log "GPO $Nom créée" -Level SUCCESS; $Stats.GpoCreees++
            # 2. Partie inutile désactivée, uniquement à la création (un réglage manuel ultérieur est respecté)
            if ($Statut) { $Gpo.GpoStatus = $Statut; Write-Log "GPO $Nom : statut $Statut" -Level INFO }
        }
        catch { Write-Log "ECHEC création GPO $Nom : $($_.Exception.Message)" -Level ERROR; $Stats.Erreurs++; continue }
    }

    # 3. Liaison
    $LienExistant = $null
    if (Test-OuExiste $DN) {
        $LienExistant = (Get-GPInheritance -Target $DN).GpoLinks | Where-Object { $_.DisplayName -eq $Nom }
    }
    if ($LienExistant) { Write-Log "GPO $Nom déjà liée à $DN (ordre $($LienExistant.Order))" -Level INFO; continue }

    if ($PSCmdlet.ShouldProcess("$Nom -> $DN (ordre $Ordre)", 'Lier la GPO')) {
        try {
            New-GPLink -Name $Nom -Target $DN -LinkEnabled Yes | Out-Null
            $Stats.Liens++
            if ($Ordre -gt 0) {
                $NbLiens = @((Get-GPInheritance -Target $DN).GpoLinks).Count
                Set-GPLink -Name $Nom -Target $DN -Order ([Math]::Min($Ordre, $NbLiens)) | Out-Null
            }
            Write-Log "GPO $Nom liée à $DN" -Level SUCCESS
        }
        catch { Write-Log "ECHEC liaison GPO $Nom sur $DN : $($_.Exception.Message)" -Level ERROR; $Stats.Erreurs++ }
    }
}
#endregion

#region --- Passe 2 : paramètres des GPO ---------------------------------------------------------
# Extensions côté client (CSE) déclarées sur l'objet GPO pour que les postes traitent les fichiers déposés
$CSE = @{
    Securite    = '[{827D319E-6EAC-11D2-A4EA-00C04F79F83A}{803E14A0-B4FB-11D0-A0D0-00A0C90F574B}]'
    Lecteurs    = '[{5794DAFD-BE60-433F-88A2-1A31939AC01F}{2EA1A81B-48E5-45E9-8BB7-A6E3AC170006}]'
    Imprimantes = '[{BC75B1ED-5833-4858-9BB8-CBF0B166DF9D}{A8C42CEA-CDB8-4388-97F4-5831F933DA84}]'
}
$SidAdministrateurs = 'S-1-5-32-544'      # groupe local Administrateurs (BUILTIN), identique sur tous les postes

function Get-SidGroupe {
    param([string]$Nom)
    try { (Get-ADGroup -Identity $Nom).SID.Value } catch { Write-Log "Groupe $Nom introuvable : paramètre ignoré" -Level WARN; $null }
}

# Valeur de registre (fichier registry.pol, géré par le module GroupPolicy)
function Set-Registre {
    param([string]$Gpo, [string]$Cle, [string]$Valeur, [string]$Type, $Donnee)
    Set-GPRegistryValue -Name $Gpo -Key $Cle -ValueName $Valeur -Type $Type -Value $Donnee | Out-Null
}

# Fusion d'une extension dans la liste triée de l'attribut gPC*ExtensionNames
function Merge-Extensions {
    param([string]$Actuel, [string]$Ajout)
    $Table = @{}
    foreach ($Bloc in ([regex]::Matches("$Actuel$Ajout", '\[([^\]]+)\]') | ForEach-Object { $_.Groups[1].Value })) {
        $Guids = [regex]::Matches($Bloc, '\{[0-9A-Fa-f-]{36}\}') | ForEach-Object { $_.Value.ToUpper() }
        $Cse = $Guids[0]
        if (-not $Table.ContainsKey($Cse)) { $Table[$Cse] = [System.Collections.Generic.SortedSet[string]]::new() }
        $Guids | Select-Object -Skip 1 | ForEach-Object { [void]$Table[$Cse].Add($_) }
    }
    ($Table.Keys | Sort-Object | ForEach-Object { '[' + $_ + (($Table[$_]) -join '') + ']' }) -join ''
}

# Dépôt d'un fichier dans SYSVOL (modèle de sécurité ou préférence), puis déclaration de l'extension
# et incrément de version (AD et GPT.INI) pour que les postes réappliquent la GPO.
# Le fichier n'est réécrit que si son contenu change.
function Set-FichierGpo {
    param([string]$Gpo, [ValidateSet('Machine','User')][string]$Partie, [string]$CheminRelatif,
          [string]$Contenu, [string]$Encodage, [string]$Extension)
    $Objet  = Get-GPO -Name $Gpo
    $Id     = '{' + $Objet.Id.ToString().ToUpper() + '}'
    $Racine = "\\$DnsRoot\SYSVOL\$DnsRoot\Policies\$Id"
    $Chemin = Join-Path $Racine "$Partie\$CheminRelatif"

    if ((Test-Path $Chemin) -and ((Get-Content $Chemin -Raw) -eq $Contenu)) { Write-Log "GPO $Gpo : $CheminRelatif déjà à jour" -Level INFO; return }

    New-Item -Path (Split-Path $Chemin) -ItemType Directory -Force | Out-Null
    Set-Content -Path $Chemin -Value $Contenu -Encoding $Encodage -NoNewline

    $DnGpo     = "CN=$Id,CN=Policies,CN=System,$DomainDN"
    $Attribut  = if ($Partie -eq 'Machine') { 'gPCMachineExtensionNames' } else { 'gPCUserExtensionNames' }
    $AdGpo     = Get-ADObject -Identity $DnGpo -Properties versionNumber, $Attribut
    $Increment = if ($Partie -eq 'Machine') { 1 } else { 65536 }      # 16 bits hauts = utilisateur, bas = ordinateur
    $Version   = [int]$AdGpo.versionNumber + $Increment
    Set-ADObject -Identity $DnGpo -Replace @{ versionNumber = $Version; $Attribut = (Merge-Extensions $AdGpo.$Attribut $Extension) }

    $GptIni = Join-Path $Racine 'GPT.INI'
    $Ini = if (Test-Path $GptIni) { Get-Content $GptIni -Raw } else { "[General]`r`nVersion=0`r`n" }
    $Ini = if ($Ini -match '(?m)^Version=\d+') { $Ini -replace '(?m)^Version=\d+', "Version=$Version" } else { $Ini.TrimEnd() + "`r`nVersion=$Version`r`n" }
    Set-Content -Path $GptIni -Value $Ini -Encoding Ascii -NoNewline
    Write-Log "GPO $Gpo : $CheminRelatif écrit (version $Version)" -Level SUCCESS
}

# Modèle de sécurité (GptTmpl.inf) : appartenance aux groupes restreints et droits utilisateur
function Set-ModeleSecurite {
    param([string]$Gpo, [string[]]$GroupMembership = @(), [string[]]$PrivilegeRights = @())
    $L = @('[Unicode]', 'Unicode=yes', '[Version]', 'signature="$CHICAGO$"', 'Revision=1')
    if ($GroupMembership) { $L += '[Group Membership]'; $L += $GroupMembership }
    if ($PrivilegeRights) { $L += '[Privilege Rights]'; $L += $PrivilegeRights }
    Set-FichierGpo -Gpo $Gpo -Partie Machine -CheminRelatif 'Microsoft\Windows NT\SecEdit\GptTmpl.inf' `
                   -Contenu (($L -join "`r`n") + "`r`n") -Encodage Unicode -Extension $CSE.Securite
}

# Ajout d'un groupe de domaine au groupe local Administrateurs, sans retirer les membres existants
# (forme « Membre de » des groupes restreints, et non « Membres », qui viderait le groupe local)
function Set-AdminsLocaux {
    param([string]$Gpo, [string]$Groupe)
    $Sid = Get-SidGroupe $Groupe; if (-not $Sid) { return }
    Set-ModeleSecurite -Gpo $Gpo -GroupMembership @("*$($Sid)__Memberof = *$SidAdministrateurs")
}

# Identifiant stable d'un élément de préférence : le fichier reste identique d'une exécution à l'autre
function Get-UidStable {
    param([string]$Texte)
    $Hash = [System.Security.Cryptography.MD5]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($Texte))
    '{' + ([guid]::new($Hash)).ToString().ToUpper() + '}'
}

function Get-FiltreGroupes {
    param([string[]]$Groupes)
    $Filtres = @(); $Premier = $true
    foreach ($G in $Groupes) {
        $Sid = Get-SidGroupe $G; if (-not $Sid) { continue }
        $Bool = if ($Premier) { 'AND' } else { 'OR' }; $Premier = $false
        $Filtres += "<FilterGroup bool=`"$Bool`" not=`"0`" name=`"$NetBIOS\$G`" sid=`"$Sid`" userContext=`"1`" primaryGroup=`"0`" localGroup=`"0`"/>"
    }
    if ($Filtres) { '<Filters>' + ($Filtres -join '') + '</Filters>' } else { $null }
}

$Horodatage = '2026-12-14 00:00:00'     # fixe, pour que le fichier ne change pas à chaque exécution

$Parametres = [ordered]@{
    'C_ALL_SecuriteBitLocker' = {
        param($G)
        $K = 'HKLM\SOFTWARE\Policies\Microsoft\FVE'
        Set-Registre $G $K 'EncryptionMethodWithXtsOs'      DWord 7     # XTS-AES 256 bits, disque système
        Set-Registre $G $K 'EncryptionMethodWithXtsFdv'     DWord 7     # XTS-AES 256 bits, disques fixes
        Set-Registre $G $K 'EncryptionMethodWithXtsRdv'     DWord 4     # AES-CBC 256 bits, disques amovibles (compatibilité)
        Set-Registre $G $K 'OSRecovery'                     DWord 1     # récupération du disque système configurée
        Set-Registre $G $K 'OSRecoveryPassword'             DWord 2     # mot de passe de récupération autorisé
        Set-Registre $G $K 'OSRecoveryKey'                  DWord 2     # clé de récupération autorisée
        Set-Registre $G $K 'OSManageDRA'                    DWord 0
        Set-Registre $G $K 'OSHideRecoveryPage'             DWord 1     # l'utilisateur ne gère pas la récupération
        Set-Registre $G $K 'OSActiveDirectoryBackup'        DWord 1     # sauvegarde dans l'AD
        Set-Registre $G $K 'OSActiveDirectoryInfoToStore'   DWord 1     # mot de passe et paquet de clés
        Set-Registre $G $K 'OSRequireActiveDirectoryBackup' DWord 1     # pas de chiffrement sans sauvegarde AD réussie
    }
    'C_ALL_DurcissementPostes' = {
        param($G)
        foreach ($Profil in 'DomainProfile', 'StandardProfile', 'PublicProfile') {
            Set-Registre $G "HKLM\SOFTWARE\Policies\Microsoft\WindowsFirewall\$Profil" 'EnableFirewall' DWord 1
        }
        Set-Registre $G 'HKLM\SYSTEM\CurrentControlSet\Services\LanmanServer\Parameters' 'SMB1' DWord 0           # SMBv1 serveur
        Set-Registre $G 'HKLM\SYSTEM\CurrentControlSet\Services\mrxsmb10' 'Start' DWord 4                         # SMBv1 client
        Set-Registre $G 'HKLM\SYSTEM\CurrentControlSet\Services\LanmanWorkstation' 'DependOnService' MultiString @('Bowser', 'MRxSmb20', 'NSI')
        Set-AdminsLocaux $G 'GG_ADM_T2_Postes'
    }
    'C_CONCEPTION_BlocageUSB' = {
        param($G)
        Set-Registre $G 'HKLM\SOFTWARE\Policies\Microsoft\Windows\RemovableStorageDevices' 'Deny_All' DWord 1
    }
    'C_PAIEMENT_RestrictionNavigation' = {
        param($G)
        Set-Registre $G 'HKLM\SOFTWARE\Policies\Microsoft\Edge\URLBlocklist' '1' String '*'
        Set-Registre $G 'HKLM\SOFTWARE\Policies\Microsoft\Edge\URLAllowlist' '1' String $SiteBanque
        Set-Registre $G 'HKLM\SOFTWARE\Policies\Microsoft\Edge\URLAllowlist' '2' String 'edge://*'
        Set-Registre $G 'HKLM\SOFTWARE\Policies\Microsoft\Edge' 'InPrivateModeAvailability' DWord 1          # navigation privée désactivée
        if ($SiteBanque -like '*example*') { Write-Log "C_PAIEMENT_RestrictionNavigation : site bancaire fictif ($SiteBanque), relancer avec -SiteBanque" -Level WARN }
    }
    'C_PARTAGES_OuvertureSession' = {
        param($G)
        $Sid = Get-SidGroupe 'GG_SAR_Tous'; if (-not $Sid) { return }
        Set-ModeleSecurite -Gpo $G -PrivilegeRights @("SeInteractiveLogonRight = *$Sid,*$SidAdministrateurs")
    }
    'C_SERVEURS_AdminsLocaux' = {
        param($G)
        Set-AdminsLocaux $G 'GG_ADM_T1_Serveurs'
    }
    'U_ALL_LecteursReseau' = {
        param($G)
        $Racine = "\\$DnsRoot"
        $Defs = @(
            @{ Lettre = $Lecteurs.Perso;  Libelle = 'Perso';  Chemin = "$Racine\perso\%USERNAME%"; Groupes = @() }
            @{ Lettre = $Lecteurs.Commun; Libelle = 'Commun'; Chemin = "$Racine\partages\Commun";  Groupes = @() }
            @{ Lettre = $Lecteurs.Plans;  Libelle = 'Plans';  Chemin = "$Racine\partages\Plans";   Groupes = @('GG_USR_Conception', 'GG_USR_Production') }
        )
        foreach ($Pop in 'INF', 'USR', 'DIR', 'CPT') {
            $Defs += @{ Lettre = $Lecteurs.Population; Libelle = $Pop; Chemin = "$Racine\partages\$Pop"; Groupes = @("GG_$($Pop)_Tous") }
        }
        $Items = foreach ($D in $Defs) {
            $Filtre = if ($D.Groupes) { Get-FiltreGroupes $D.Groupes } else { '' }
            if ($D.Groupes -and -not $Filtre) { continue }      # groupes absents : lecteur non posé
            $L = $D.Lettre
            "<Drive clsid=`"{935D1B74-9CB8-4e3c-9914-7DD559B7A417}`" name=`"$($L):`" status=`"$($L):`" image=`"2`" changed=`"$Horodatage`" uid=`"$(Get-UidStable "$G|$L|$($D.Chemin)")`" bypassErrors=`"1`">" +
            "<Properties action=`"U`" thisDrive=`"NOCHANGE`" allDrives=`"NOCHANGE`" userName=`"`" path=`"$($D.Chemin)`" label=`"$($D.Libelle)`" persistent=`"1`" useLetter=`"1`" letter=`"$L`"/>" +
            "$Filtre</Drive>"
        }
        $Xml = "<?xml version=`"1.0`" encoding=`"utf-8`"?>`r`n<Drives clsid=`"{8FDDCC1A-0C3C-43cd-A6B4-71A6DF20DA8C}`">" + ($Items -join '') + "</Drives>"
        Set-FichierGpo -Gpo $G -Partie User -CheminRelatif 'Preferences\Drives\Drives.xml' -Contenu $Xml -Encodage UTF8 -Extension $CSE.Lecteurs
    }
    'U_ALL_Imprimantes' = {
        param($G)
        $Nom = Split-Path $Imprimante -Leaf
        $Xml = "<?xml version=`"1.0`" encoding=`"utf-8`"?>`r`n<Printers clsid=`"{1F577D12-3D1B-471e-A1B7-060317597B9C}`">" +
               "<SharedPrinter clsid=`"{9A5E9697-9095-436d-A0EE-4D128FDFBCE5}`" name=`"$Nom`" status=`"$Nom`" image=`"2`" changed=`"$Horodatage`" uid=`"$(Get-UidStable "$G|$Imprimante")`" bypassErrors=`"1`">" +
               "<Properties action=`"U`" comment=`"`" path=`"$Imprimante`" location=`"`" default=`"1`" skipLocal=`"0`" deleteAll=`"0`" persistent=`"0`" deleteMaps=`"0`" port=`"`"/>" +
               "</SharedPrinter></Printers>"
        Set-FichierGpo -Gpo $G -Partie User -CheminRelatif 'Preferences\Printers\Printers.xml' -Contenu $Xml -Encodage UTF8 -Extension $CSE.Imprimantes
    }
    'U_SAR_HorairesConnexion' = {
        param($G)
        Write-Log "U_SAR_HorairesConnexion : non automatisée. Windows ne ferme pas une session ouverte à la fin des heures d'ouverture de session ; il faut une tâche planifiée (préavis + déconnexion) et les plages horaires sur les comptes, que AddUsersAndComputers ne pose pas encore" -Level WARN
    }
}

if ($SansParametres) {
    Write-Log "Paramètres non posés (-SansParametres)" -Level INFO
}
else {
    foreach ($Nom in ($Lignes | ForEach-Object { $_.Nom.Trim() } | Where-Object { $Parametres.Contains($_) } | Select-Object -Unique)) {
        if (-not (Get-GpoParNom $Nom)) {
            if (-not $WhatIfPreference) { Write-Log "Paramètres de $Nom ignorés : GPO absente" -Level ERROR; $Stats.Erreurs++ }
            else { [void]$PSCmdlet.ShouldProcess($Nom, 'Poser les paramètres') }
            continue
        }
        if ($PSCmdlet.ShouldProcess($Nom, 'Poser les paramètres')) {
            try   { & $Parametres[$Nom] $Nom; $Stats.Parametrees++; Write-Log "GPO $Nom : paramètres posés" -Level SUCCESS }
            catch { Write-Log "ECHEC paramètres de $Nom : $($_.Exception.Message)" -Level ERROR; $Stats.Erreurs++ }
        }
    }
}
#endregion

$Bilan = "Bilan - $($Stats.GpoCreees) GPO créée(s), $($Stats.Liens) lien(s) posé(s), $($Stats.Parametrees) GPO paramétrée(s), " +
         "$($Stats.Ignores) déjà présente(s), $($Stats.Erreurs) erreur(s)"
Write-Log $Bilan -Level INFO
Write-Host $Bilan
