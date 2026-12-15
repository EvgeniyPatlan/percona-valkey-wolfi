// valkey-wolfi-incremental: on every push, rebuild only what changed (scripts/build.sh), in every series (series/*/:
// a change to one series' inputs rebuilds that series, a change to the shared tooling every series), then run the test
// suites, the CVE gate and signing of the images it rebuilt, and push those to docker.io/perconalab as <tag>-wolfi-ci (plus
// <full version>-<build number>-wolfi-ci). Signed with the CI key pair, never the release keys. The package repo,
// stamps, digests, generated lock files and the local registry are cached in S3 between ephemeral agents, so
// build.sh's plan sees the state of the last successful run. See jenkins/README.md.

def sharedEntries = 'sources out/cache/git out/cache/ccache out/cache/cargo'
// per series: out/<series>/{repo,stamps,results,images,ci-locks} (filled in once the checkout lists the series)
def stateEntries = 'volume:valkey-wolfi-registry'
def awsBinding = { -> [[$class: 'AmazonWebServicesCredentialsBinding', credentialsId: 'AWS_CREDENTIALS_ID',
    accessKeyVariable: 'AWS_ACCESS_KEY_ID', secretKeyVariable: 'AWS_SECRET_ACCESS_KEY']] }

pipeline {
    agent {
        label "${params.AGENT_LABEL ?: 'valkey-wolfi-x64'}"
    }
    parameters {
        string(name: 'GIT_REPO', defaultValue: 'https://github.com/EvgeniyPatlan/percona-valkey-wolfi.git',
            description: 'Repository to build')
        string(name: 'GIT_BRANCH', defaultValue: 'main', description: 'Branch to build')
        booleanParam(name: 'PUBLISH', defaultValue: true,
            description: 'Push the rebuilt images to docker.io/perconalab as -wolfi-ci tags')
        string(name: 'AGENT_LABEL', defaultValue: 'valkey-wolfi-x64',
            description: 'x86_64 agent: privileged docker, 300 GB disk (jenkins/README.md)')
        string(name: 'CACHE_URL', defaultValue: 's3://ps-build-cache/valkey-wolfi', description: 'S3 prefix of the build caches')
    }
    options {
        skipDefaultCheckout()
        disableConcurrentBuilds()
        timestamps()
        timeout(time: 8, unit: 'HOURS')
        buildDiscarder(logRotator(numToKeepStr: '50', artifactNumToKeepStr: '10'))
    }
    environment {
        // the CI key dir: apk key name valkey-wolfi-dev, cosign.pub next to it (jenkins/scripts/install-keys.sh)
        KEY_DIR = "${env.HOME}/.config/valkey-wolfi-ci"
    }
    stages {
        stage('Checkout') {
            steps {
                deleteDir()
                checkout([$class: 'GitSCM', branches: [[name: params.GIT_BRANCH]],
                    userRemoteConfigs: [[url: params.GIT_REPO]],
                    extensions: [[$class: 'CloneOption', shallow: false, noTags: false]]])
                sh 'git log -1 --format="%H %s"'
            }
        }
        stage('Preflight') {
            steps {
                // every series: its version file and inputs (the job builds all of them)
                sh 'for s in $(jenkins/scripts/series.sh); do SERIES=$s jenkins/scripts/preflight.sh incremental; done'
            }
        }
        stage('Restore caches') {
            steps {
                script {
                    env.SERIES_LIST = sh(returnStdout: true, script: 'jenkins/scripts/series.sh').trim().replaceAll('\\s+', ' ')
                    for (s in env.SERIES_LIST.split(' ')) {
                        stateEntries += ['repo', 'stamps', 'results', 'images', 'ci-locks'].collect { " out/${s}/${it}" }.join('')
                    }
                    echo "series: ${env.SERIES_LIST}"
                }
                withCredentials(awsBinding()) {
                    sh 'CACHE_URL="$CACHE_URL/shared" jenkins/scripts/cache.sh restore ' + sharedEntries
                    sh 'CACHE_URL="$CACHE_URL/incremental" jenkins/scripts/cache.sh restore ' + stateEntries
                    sh 'for s in $SERIES_LIST; do SERIES=$s jenkins/scripts/locks.sh unstash; done'
                }
            }
        }
        stage('Keys') {
            steps {
                withCredentials([file(credentialsId: 'valkey-wolfi-ci-apk-key', variable: 'APK_KEY_FILE'),
                        file(credentialsId: 'valkey-wolfi-ci-cosign-key', variable: 'COSIGN_KEY_FILE'),
                        string(credentialsId: 'valkey-wolfi-ci-cosign-password', variable: 'COSIGN_PASSWORD')]) {
                    sh 'jenkins/scripts/install-keys.sh install ci'
                }
            }
        }
        stage('Plan') {
            steps {
                // out/<series>/ci-changed.txt: the images of that series to rebuild; CHANGED: <series>:<image> pairs
                sh '''
                    make tools-pull registry-up
                    mkdir -p out
                    : > out/ci-changed.txt
                    for s in $SERIES_LIST; do
                        mkdir -p "out/$s"
                        SERIES=$s scripts/build.sh -n | tee "out/$s/ci-plan.txt"
                        jenkins/scripts/changed.sh images < "out/$s/ci-plan.txt" > "out/$s/ci-changed.txt"
                        sed "s|^|$s:|" "out/$s/ci-changed.txt" >> out/ci-changed.txt
                    done
                '''
                script {
                    env.CHANGED = readFile('out/ci-changed.txt').trim().replaceAll('\\s+', ' ')
                    echo "images to rebuild: ${env.CHANGED ?: 'none'}"
                }
            }
        }
        stage('Build') {
            when { expression { env.CHANGED } }
            steps {
                // BUILD_ID (the Jenkins build number) adds a <full version>-<n> tag to each rebuilt image
                sh '''
                    for s in $SERIES_LIST; do
                        [ -s "out/$s/ci-changed.txt" ] || continue
                        SERIES=$s scripts/build.sh
                    done
                '''
            }
        }
        stage('Test') {
            when { expression { env.CHANGED } }
            steps {
                sh '''
                    for s in $SERIES_LIST; do
                        [ -s "out/$s/ci-changed.txt" ] || continue
                        for t in $(jenkins/scripts/changed.sh tests $(cat "out/$s/ci-changed.txt")); do
                            make SERIES="$s" "$t"
                        done
                    done
                '''
            }
        }
        stage('Scan and sign') {
            when { expression { env.CHANGED } }
            steps {
                withCredentials([string(credentialsId: 'valkey-wolfi-ci-cosign-password', variable: 'COSIGN_PASSWORD')]) {
                    sh '''
                        rc=0
                        for c in $CHANGED; do make SERIES="${c%%:*}" "scan-${c#*:}" || rc=1; done
                        [ "$rc" = 0 ]
                        for c in $CHANGED; do
                            SERIES=${c%%:*} scripts/sign.sh sign "${c#*:}" && SERIES=${c%%:*} scripts/sign.sh verify "${c#*:}"
                        done
                    '''
                }
            }
        }
        stage('Publish') {
            when { expression { env.CHANGED && params.PUBLISH } }
            steps {
                withCredentials([usernamePassword(credentialsId: 'hub.docker.com',
                        usernameVariable: 'DOCKER_USER', passwordVariable: 'DOCKER_PASS')]) {
                    sh '''
                        for s in $SERIES_LIST; do
                            [ -s "out/$s/ci-changed.txt" ] || continue
                            SERIES=$s COSIGN_PUB="$KEY_DIR/cosign.pub" \\
                                jenkins/scripts/publish.sh perconalab -wolfi-ci $(cat "out/$s/ci-changed.txt")
                        done
                    '''
                }
            }
        }
        stage('Save caches') {
            steps {
                withCredentials(awsBinding()) {
                    sh 'for s in $SERIES_LIST; do SERIES=$s jenkins/scripts/locks.sh stash; done'
                    sh 'CACHE_URL="$CACHE_URL/shared" jenkins/scripts/cache.sh save ' + sharedEntries
                    sh 'CACHE_URL="$CACHE_URL/incremental" jenkins/scripts/cache.sh save ' + stateEntries
                }
            }
        }
    }
    post {
        always {
            sh 'jenkins/scripts/install-keys.sh clean ci || true'
            sh 'for s in $SERIES_LIST; do make SERIES="$s" report || true; done'
            archiveArtifacts artifacts: 'out/ci-changed.txt, out/*/ci-plan.txt, out/*/report-*.tar.gz, out/*/results/**',
                allowEmptyArchive: true
        }
    }
}
