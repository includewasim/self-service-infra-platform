import { createTemplateAction } from '@backstage/plugin-scaffolder-node';
import { resolveSafeChildPath } from '@backstage/backend-plugin-api';
import { exec } from 'child_process';
import { promisify } from 'util';
import * as yaml from 'js-yaml';
import * as fs from 'fs';
import * as path from 'path';

const execAsync = promisify(exec);

export const createTerraformApplyAction = () => {
  return createTemplateAction({
    id: 'terraform:apply',
    description: 'Runs terraform init and apply against a rendered module directory',
    schema: {
      input: {
        type: 'object',
        required: ['workingDirectory'],
        properties: {
          workingDirectory: {
            type: 'string',
            description: 'Path to the rendered Terraform module, relative to the workspace',
          },
        },
      },
    },
    async handler(ctx) {
      const { workingDirectory } = ctx.input as { workingDirectory: string };
      const cwd = resolveSafeChildPath(ctx.workspacePath, workingDirectory);

      ctx.logger.info(`Running terraform init in ${cwd}`);
      await execAsync('terraform init -input=false', { cwd });

      ctx.logger.info('Running terraform apply');
      const { stdout, stderr } = await execAsync(
        'terraform apply -auto-approve -input=false',
        { cwd },
      );

      ctx.logger.info(stdout);
      if (stderr) {
        ctx.logger.warn(stderr);
      }
    },
  });
};

// Fields that are server-assigned bookkeeping, never something we declare.
// Same rules we applied by hand when cleaning team-alpha's manifests.
function stripServerFields(obj: any): any {
  if (obj?.metadata) {
    delete obj.metadata.creationTimestamp;
    delete obj.metadata.resourceVersion;
    delete obj.metadata.uid;
    delete obj.metadata.generation;
    delete obj.metadata.managedFields;
    delete obj.metadata.selfLink;
    if (obj.metadata.labels) {
      delete obj.metadata.labels['kubernetes.io/metadata.name'];
    }
    if (obj.metadata.annotations?.['kubectl.kubernetes.io/last-applied-configuration']) {
      delete obj.metadata.annotations['kubectl.kubernetes.io/last-applied-configuration'];
    }
  }
  delete obj.status;
  return obj;
}

export const createTerraformExportManifestsAction = () => {
  return createTemplateAction({
    id: 'terraform:export-manifests',
    description: 'Exports live cluster resources as clean YAML manifests for GitOps',
    schema: {
      input: {
        type: 'object',
        required: ['tenantName', 'outputDirectory'],
        properties: {
          tenantName: {
            type: 'string',
            description: 'The namespace/tenant these resources belong to',
          },
          outputDirectory: {
            type: 'string',
            description: 'Where to write the cleaned manifests, relative to the workspace',
          },
        },
      },
    },
    async handler(ctx) {
      const { tenantName, outputDirectory } = ctx.input as {
        tenantName: string;
        outputDirectory: string;
      };
      const outDir = resolveSafeChildPath(ctx.workspacePath, outputDirectory);
      fs.mkdirSync(outDir, { recursive: true });

      const resources: [string, string, string][] = [
        ['namespace', tenantName, 'namespace.yaml'],
        ['serviceaccount', 'app-service-account', 'service-account.yaml'],
        ['role', 'app-limited-access', 'role.yaml'],
        ['rolebinding', 'app-role-binding', 'role-binding.yaml'],
        ['resourcequota', `${tenantName}-quota`, 'resource-quota.yaml'],
      ];

      for (const [kind, name, filename] of resources) {
        const namespaceFlag = kind === 'namespace' ? '' : `-n ${tenantName}`;
        const { stdout } = await execAsync(
          `kubectl get ${kind} ${name} ${namespaceFlag} -o json`,
        );
        const parsed = stripServerFields(JSON.parse(stdout));
        const cleanYaml = yaml.dump(parsed, { noRefs: true });
        fs.writeFileSync(path.join(outDir, filename), cleanYaml);
        ctx.logger.info(`Exported ${filename}`);
      }
    },
  });
};
