#Requires -Modules ActiveDirectory
<#
.SYNOPSIS
    Création et renouvellement des comptes d'administration (MATRICULE-A0/A1/A2) à partir de
    l'export « Export AD - Comptes admin » du registre des matricules.

.DESCRIPTION
    Entrée : Export-AD-ComptesAdmin.csv (Fichier > Télécharger > CSV depuis l'onglet du registre)
             colonnes CompteAdmin, Matricule, Niveau, Expiration (aaaa-mm-jj), Ticket

    Pour chaque ligne :
      - le compte standard du matricule doit exister (il fournit le prénom, le nom et le nom affiché) ;
      - compte absent : création dans _ADMIN/Comptes-T<n>, mot de passe aléatoire à changer à la
        première connexion, exporté dans le dossier des secrets (hors dépôt Git) ;
      - compte présent : renouvellement de la date d'expiration si elle a changé dans le registre ;
      - dans les deux cas : appartenance au groupe du niveau et à Protected Users vérifiée.

    Règles appliquées (naming-agrisky.md, comptes d'administration) :
      - sAMAccountName = CompteAdmin (ex. JD0042I-A1), EmployeeID = matricule ;
      - UPN = <compte en minuscules>@agrisky.lan (ex. jd0042i-a1@agrisky.lan), aucune adresse mail ;
      - niveau 0 -> GG_ADM_T0_Annuaire, 1 -> GG_ADM_T1_Serveurs, 2 -> GG_ADM_T2_Postes ;
      - membre de Protected Users, compte sensible non délégable ;
      - expiration obligatoire, 6 mois au plus : une date vide ou plus lointaine est ramenée à 6 mois.

    Le script est idempotent et ne retire rien : ni compte, ni groupe. La désactivation des comptes
    d'administration se fait avec AGRISKY-DisableUsers.ps1, en même temps que le compte standard.

.EXAMPLE
    .\AGRISKY-AddAdminAccounts.ps1 -WhatIf -Verbose     # simulation, rien n'est créé
    .\AGRISKY-AddAdminAccounts.ps1 -Verbose              # exécution réelle (compte Tier 0)
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$FichierComptes = (Join-Path $PSScriptRoot 'Export-AD-ComptesAdmin.csv'),
    [ValidateRange(14, 64)]
    [int]$LongueurMdp       = 20,
    [ValidateRange(1, 12)]
    [int]$DureeMaxMois      = 6,
    # Dossier d'export des mots de passe : HORS du dépôt Git, accès restreint
    [string]$DossierMdp     = 'C:\Ressources\Secrets'
)

$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory

#region --- Journalisation ---------------------------------------------------------------------
$LogFolder = Join-Path $PSScriptRoot 'Les Logs Scripts'
$LogFile   = Join-Path $LogFolder "LogsduScript-Agrisky-AddAdminAccounts_$(Get-Date -Format 'yyyy-MM-dd').log"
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

#region --- Fonctions utilitaires ----------------------------------------------------------------
# Mot de passe aléatoire : 1 majuscule, 1 minuscule, 1 chiffre, 1 spécial minimum, sans caractères ambigus
$Rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
function Get-Aleatoire {
    param([uint32]$Max)
    $Octets = [byte[]]::new(4)
    $Rng.GetBytes($Octets)
    [BitConverter]::ToUInt32($Octets, 0) % $Max
}
function New-MotDePasse {
    param([int]$Longueur = 20)
    $Maj = 'ABCDEFGHJKLMNPQRSTUVWXYZ'; $Min = 'abcdefghijkmnpqrstuvwxyz'
    $Chi = '23456789';                 $Spe = '!@#$%*-_+=?'
    $Tous = $Maj + $Min + $Chi + $Spe
    $Car  = @($Maj[(Get-Aleatoire $Maj.Length)], $Min[(Get-Aleatoire $Min.Length)],
              $Chi[(Get-Aleatoire $Chi.Length)], $Spe[(Get-Aleatoire $Spe.Length)])
    $Car += 1..($Longueur - 4) | ForEach-Object { $Tous[(Get-Aleatoire $Tous.Length)] }
    -join ($Car | Sort-Object { Get-Aleatoire ([uint32]::MaxValue) })
}

# "_ADMIN/Comptes-T0" -> "OU=Comptes-T0,OU=_ADMIN,DC=agrisky,DC=lan"
function ConvertTo-OuDN {
    param([string]$Chemin)
    $Parties = $Chemin.Trim('/').Split('/')
    [array]::Reverse($Parties)
    (($Parties | ForEach-Object { "OU=$_" }) -join ',') + ",$DomainDN"
}

# Ajout dans un groupe seulement si le compte n'en est pas déjà membre (idempotence)
function Add-SiAbsent {
    param($Compte, $Groupe)
    $Membres = @(Get-ADGroupMember $Groupe | Select-Object -ExpandProperty DistinguishedName)
    if ($Compte.DistinguishedName -in $Membres) { return $false }
    if ($PSCmdlet.ShouldProcess($Compte.SamAccountName, "Ajouter au groupe $($Groupe.Name)")) {
        Add-ADGroupMember -Identity $Groupe -Members $Compte
    }
    return $true
}
#endregion

#region --- Préparation -------------------------------------------------------------------------
if (-not (Test-Path $FichierComptes)) { throw "Fichier introuvable : $FichierComptes" }
# Les CSV exportés de Google Sheets sont en UTF-8 sans BOM : sans -Encoding, PowerShell 5.1 casse les accents
$Lignes = @(Import-Csv -Path $FichierComptes -Delimiter ',' -Encoding UTF8 |
            Where-Object { "$($_.CompteAdmin)".Trim() })        # l'onglet vide exporte une ligne blanche

$Domaine   = Get-ADDomain
$DomainDN  = $Domaine.DistinguishedName
$SuffixUpn = $Domaine.DNSRoot          # agrisky.lan

# Groupe par niveau (onglet « Structure AD ») et Protected Users retrouvé par son SID (RID 525),
# indépendant de la langue d'installation des contrôleurs
$GroupesNiveau = @{ '0' = 'GG_ADM_T0_Annuaire'; '1' = 'GG_ADM_T1_Serveurs'; '2' = 'GG_ADM_T2_Postes' }
$Groupes = @{}
foreach ($N in $GroupesNiveau.Keys) {
    $G = Get-ADGroup -Filter "SamAccountName -eq '$($GroupesNiveau[$N])'" -ErrorAction SilentlyContinue
    if (-not $G) { throw "Groupe $($GroupesNiveau[$N]) absent : lancer d'abord le script de structure AD." }
    $Groupes[$N] = $G
}
$ProtectedUsers = Get-ADGroup -Identity "$($Domaine.DomainSID.Value)-525"

$OuNiveau = @{}
foreach ($N in '0', '1', '2') {
    $DN = ConvertTo-OuDN "_ADMIN/Comptes-T$N"
    if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$DN'" -ErrorAction SilentlyContinue)) {
        throw "OU $DN absente : lancer d'abord le script de structure AD."
    }
    $OuNiveau[$N] = $DN
}

$Aujourdhui   = (Get-Date).Date
$DateMax      = $Aujourdhui.AddMonths($DureeMaxMois)
$MotsDePasse  = [System.Collections.Generic.List[object]]::new()
$Stats = @{ Crees = 0; Renouveles = 0; Inchanges = 0; Erreurs = 0 }
Write-Log "Début du traitement : $($Lignes.Count) compte(s) d'administration dans l'export" -Level INFO
#endregion

#region --- Comptes d'administration ------------------------------------------------------------
foreach ($L in $Lignes) {
    $Sam      = "$($L.CompteAdmin)".Trim().ToUpper()
    $Mat      = "$($L.Matricule)".Trim().ToUpper()
    $Niveau   = "$($L.Niveau)".Trim().ToUpper() -replace '^A', ''
    $Ticket   = "$($L.Ticket)".Trim()

    # --- Contrôles de la ligne
    if ($Sam -notmatch '^([A-Z]{2}\d{4}[IE])-A([0-2])$' -or $Matches[1] -ne $Mat -or $Matches[2] -ne $Niveau) {
        Write-Log "Ligne ignorée : « $Sam » ne correspond pas au matricule « $Mat » et au niveau « A$Niveau »" -Level ERROR
        $Stats.Erreurs++; continue
    }

    # Expiration : obligatoire et limitée à la durée maximale
    $Expiration = $null
    if ("$($L.Expiration)".Trim()) {
        try { $Expiration = [datetime]::ParseExact("$($L.Expiration)".Trim(), 'yyyy-MM-dd', $null) }
        catch { Write-Log "$Sam : date d'expiration illisible « $($L.Expiration) », ligne ignorée" -Level ERROR; $Stats.Erreurs++; continue }
    }
    if (-not $Expiration -or $Expiration -gt $DateMax) {
        Write-Log "$Sam : expiration ramenée au $($DateMax.ToString('dd/MM/yyyy')) ($DureeMaxMois mois maximum)" -Level WARN
        $Expiration = $DateMax
    }
    if ($Expiration -le $Aujourdhui) {
        Write-Log "$Sam : date d'expiration déjà passée, ligne ignorée (mettre à jour le registre)" -Level ERROR
        $Stats.Erreurs++; continue
    }
    # L'AD expire le compte au début du jour donné : +1 jour pour qu'il reste utilisable le dernier jour
    $ExpirationAD = $Expiration.AddDays(1)

    # --- Compte standard de rattachement
    $Titulaire = Get-ADUser -Filter "SamAccountName -eq '$Mat'" -Properties DisplayName, Enabled
    if (-not $Titulaire) {
        Write-Log "$Sam : compte standard $Mat absent de l'AD, lancer d'abord le script des utilisateurs" -Level ERROR
        $Stats.Erreurs++; continue
    }
    if (-not $Titulaire.Enabled) {
        Write-Log "$Sam : compte standard $Mat désactivé, aucun compte d'administration créé" -Level ERROR
        $Stats.Erreurs++; continue
    }

    try {
        $Compte = Get-ADUser -Filter "SamAccountName -eq '$Sam'" -Properties AccountExpirationDate, MemberOf
        $Modifie = $false
        $Cree    = $false

        if (-not $Compte) {
            # --- Création
            $MotDePasse = New-MotDePasse -Longueur $LongueurMdp
            $Params = @{
                Name                  = "$($Titulaire.DisplayName) (A$Niveau)"
                SamAccountName        = $Sam
                UserPrincipalName     = "$($Sam.ToLower())@$SuffixUpn"
                GivenName             = $Titulaire.GivenName
                Surname               = $Titulaire.Surname
                DisplayName           = "$($Titulaire.DisplayName) (admin T$Niveau)"
                EmployeeID            = $Mat
                Description           = "Compte d'administration Tier $Niveau de $Mat (ticket GLPI $Ticket)"
                Path                  = $OuNiveau[$Niveau]
                AccountExpirationDate = $ExpirationAD
                AccountPassword       = (ConvertTo-SecureString $MotDePasse -AsPlainText -Force)
                ChangePasswordAtLogon = $true
                AccountNotDelegated   = $true
                Enabled               = $true
            }
            if ($PSCmdlet.ShouldProcess("$Sam dans $($OuNiveau[$Niveau])", "Créer le compte d'administration")) {
                $Compte = New-ADUser @Params -PassThru
                Set-ADObject $Compte -ProtectedFromAccidentalDeletion $true
                $MotsDePasse.Add([PSCustomObject]@{ Compte = $Sam; UPN = $Params.UserPrincipalName; MotDePasse = $MotDePasse })
            }
            Write-Log "$Sam créé (Tier $Niveau, expiration le $($Expiration.ToString('dd/MM/yyyy')))" -Level SUCCESS
            $Stats.Crees++; $Cree = $true
            if (-not $Compte) { continue }       # simulation : rien à ajouter aux groupes
        }
        elseif (-not $Compte.AccountExpirationDate -or $Compte.AccountExpirationDate.Date -ne $ExpirationAD.Date) {
            # --- Renouvellement (nouvelle date dans le registre, sur ticket)
            if ($PSCmdlet.ShouldProcess($Sam, "Expiration au $($Expiration.ToString('dd/MM/yyyy'))")) {
                Set-ADUser $Compte -AccountExpirationDate $ExpirationAD
            }
            Write-Log "$Sam : expiration portée au $($Expiration.ToString('dd/MM/yyyy')) (ticket GLPI $Ticket)" -Level SUCCESS
            $Modifie = $true
        }

        # --- Groupes : niveau + Protected Users
        foreach ($G in $Groupes[$Niveau], $ProtectedUsers) {
            if (Add-SiAbsent $Compte $G) {
                Write-Log "$Sam ajouté à $($G.Name)" -Level SUCCESS; $Modifie = $true
            }
        }

        if (-not $Cree) {
            if ($Modifie) { $Stats.Renouveles++ } else { $Stats.Inchanges++ }
        }
    }
    catch {
        Write-Log "ECHEC $Sam : $($_.Exception.Message)" -Level ERROR
        $Stats.Erreurs++
    }
}
$Rng.Dispose()
#endregion

#region --- Export des mots de passe initiaux ----------------------------------------------------
if ($MotsDePasse.Count -gt 0) {
    if (-not (Test-Path $DossierMdp)) {
        New-Item -Path $DossierMdp -ItemType Directory -Force | Out-Null
        # Héritage coupé : accès réservé aux administrateurs et au compte qui lance le script
        icacls $DossierMdp /inheritance:r /grant:r "*S-1-5-32-544:(OI)(CI)F" "$($env:USERDOMAIN)\$($env:USERNAME):(OI)(CI)F" | Out-Null
    }
    $FichierMdp = Join-Path $DossierMdp "MotsDePasse-Admin-Agrisky_$(Get-Date -Format 'yyyy-MM-dd_HH-mm').csv"
    $MotsDePasse | Export-Csv -Path $FichierMdp -NoTypeInformation -Delimiter ';' -Encoding UTF8
    Write-Log "Mots de passe initiaux exportés : $FichierMdp ($($MotsDePasse.Count) comptes). A supprimer après remise en main propre." -Level INFO
}
#endregion

$Bilan = "Bilan - $($Stats.Crees) créé(s), $($Stats.Renouveles) mis à jour, $($Stats.Inchanges) inchangé(s), " +
         "$($Stats.Erreurs) erreur(s)"
Write-Log $Bilan -Level INFO
Write-Host $Bilan
Write-Host "Rappel : la connexion avec un compte -A0 ou -A1 se fait uniquement depuis le bastion ORL-BAS01."
