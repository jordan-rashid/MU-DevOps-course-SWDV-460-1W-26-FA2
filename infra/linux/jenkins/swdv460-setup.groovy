// SWDV 460 - runs every time Jenkins starts (JENKINS_HOME/init.groovy.d).
// Creates the admin user, sets the Jenkins URL, stores the Nexus credentials,
// sets NEXUS_URL as a global environment variable and creates/updates both jobs.
// Reads its values from JENKINS_HOME/swdv460.properties (written by setup-redhat.sh).

import com.cloudbees.plugins.credentials.CredentialsScope
import com.cloudbees.plugins.credentials.SystemCredentialsProvider
import com.cloudbees.plugins.credentials.domains.Domain
import com.cloudbees.plugins.credentials.impl.UsernamePasswordCredentialsImpl
import hudson.model.User
import hudson.security.FullControlOnceLoggedInAuthorizationStrategy
import hudson.security.HudsonPrivateSecurityRealm
import hudson.slaves.EnvironmentVariablesNodeProperty
import javax.xml.transform.stream.StreamSource
import jenkins.model.Jenkins
import jenkins.model.JenkinsLocationConfiguration

def j = Jenkins.get()
def propsFile = new File(j.rootDir, 'swdv460.properties')
if (!propsFile.exists()) {
    println '[swdv460] no swdv460.properties - nothing to do'
    return
}
def p = new Properties()
propsFile.withInputStream { p.load(it) }

// 1. Security: local user database, admin account, login required
def realm = j.securityRealm
if (!(realm instanceof HudsonPrivateSecurityRealm)) {
    realm = new HudsonPrivateSecurityRealm(false)
    j.securityRealm = realm
}
if (User.getById('admin', false) == null) {
    realm.createAccount('admin', p.getProperty('jenkins.admin.password'))
    println '[swdv460] created Jenkins user admin'
}
def strategy = new FullControlOnceLoggedInAuthorizationStrategy()
strategy.allowAnonymousRead = false
j.authorizationStrategy = strategy
j.numExecutors = 1

// 2. Jenkins URL (used in links and by the GitHub plugin)
def location = JenkinsLocationConfiguration.get()
location.url = p.getProperty('jenkins.url')
location.save()

// 3. Nexus credentials (id: nexus-credentials)
def store = SystemCredentialsProvider.getInstance().getStore()
def nexusCred = new UsernamePasswordCredentialsImpl(
        CredentialsScope.GLOBAL, 'nexus-credentials', 'NexusOSS admin on the Windows instance',
        p.getProperty('nexus.user'), p.getProperty('nexus.password'))
def existing = SystemCredentialsProvider.getInstance().credentials.find { it.id == 'nexus-credentials' }
if (existing) {
    store.updateCredentials(Domain.global(), existing, nexusCred)
} else {
    store.addCredentials(Domain.global(), nexusCred)
}

// 4. Global environment variables used by "make publish"
def globalProps = j.globalNodeProperties
def envProp = globalProps.get(EnvironmentVariablesNodeProperty)
if (envProp == null) {
    envProp = new EnvironmentVariablesNodeProperty()
    globalProps.add(envProp)
}
envProp.envVars.put('NEXUS_URL', p.getProperty('nexus.url'))
envProp.envVars.put('NEXUS_REPO', 'swdv460-raw')

// 5. Jobs
['manual', 'automated'].each { kind ->
    def name = p.getProperty("job.${kind}.name")
    def xmlFile = new File(j.rootDir, "swdv460-jobs/${kind}-job.xml")
    if (!name || !xmlFile.exists()) {
        return
    }
    def item = j.getItemByFullName(name)
    if (item == null) {
        xmlFile.withInputStream { j.createProjectFromXML(name, it) }
        println "[swdv460] created job '${name}'"
    } else {
        xmlFile.withInputStream { item.updateByXml(new StreamSource(it)) }
        println "[swdv460] updated job '${name}'"
    }
}

j.save()
println '[swdv460] Jenkins configuration complete'
